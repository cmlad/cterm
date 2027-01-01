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
private let muxStreamSocketType: Int32 = SOCK_STREAM
private func muxDisableSigPipe(_ fd: Int32) {
    var one: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
}
private func muxSocketSend(_ fd: Int32, _ pointer: UnsafeRawPointer?, _ length: Int) -> Int {
    Darwin.send(fd, pointer, length, 0)
}
#elseif canImport(Musl)
private let muxStreamSocketType: Int32 = SOCK_STREAM
private func muxDisableSigPipe(_ fd: Int32) {}
private func muxSocketSend(_ fd: Int32, _ pointer: UnsafeRawPointer?, _ length: Int) -> Int {
    Musl.send(fd, pointer, length, Int32(MSG_NOSIGNAL))
}
#else
private let muxStreamSocketType: Int32 = Int32(SOCK_STREAM.rawValue)
private func muxDisableSigPipe(_ fd: Int32) {}
private func muxSocketSend(_ fd: Int32, _ pointer: UnsafeRawPointer?, _ length: Int) -> Int {
    Glibc.send(fd, pointer, length, Int32(MSG_NOSIGNAL))
}
#endif

nonisolated final class MuxServer: @unchecked Sendable {
    enum ServerError: LocalizedError {
        case socket(Int32)
        case endpoint(String)
        case protocolFailure(String)

        var errorDescription: String? {
            switch self {
            case .socket(let code): String(cString: strerror(code))
            case .endpoint(let message), .protocolFailure(let message): message
            }
        }
    }

    final class CheckpointSpool: @unchecked Sendable {
        var fd: Int32
        let paneID: MuxPaneID
        let generation: UInt64
        let snapshotID: UUID
        let metadata: MuxProcessMetadata
        let exitStatus: Int32?
        let shouldRetainInViewerOnExit: Bool
        var hasLegacyTsp: Bool
        /// Number of `liveEvents` entries up through `.paneBootstrapGrid` that must move into
        /// `outbound` before checkpoint chunks may be enqueued. Tracked explicitly so newer live
        /// events appended behind the header cannot starve checkpoint draining.
        var headerEventsRemaining: Int
        var waitingForLegacyTsp = false
        var tspExhausted = false
        var trailerSent = false
        var readBuffer = [UInt8](repeating: 0, count: MuxLimits.dataChunkBytes)
        init(
            fd: Int32,
            paneID: MuxPaneID,
            generation: UInt64,
            snapshotID: UUID,
            metadata: MuxProcessMetadata,
            exitStatus: Int32?,
            shouldRetainInViewerOnExit: Bool,
            hasLegacyTsp: Bool,
            headerEventsRemaining: Int
        ) {
            self.fd = fd
            self.paneID = paneID
            self.generation = generation
            self.snapshotID = snapshotID
            self.metadata = metadata
            self.exitStatus = exitStatus
            self.shouldRetainInViewerOnExit = shouldRetainInViewerOnExit
            self.hasLegacyTsp = hasLegacyTsp
            self.headerEventsRemaining = headerEventsRemaining
            self.tspExhausted = !hasLegacyTsp
        }
        func closeFile() {
            if fd >= 0 { close(fd); fd = -1 }
        }
        deinit { closeFile() }
    }

    struct LiveTspUnit {
        let paneID: MuxPaneID
        let updates: [MuxTspApplied]
        var windowFrame: Data? = nil
    }

    enum BufferedPaneEvent {
        case display(MuxPaneID, Data)
        case control(Data)
        case tsp(LiveTspUnit)
    }

    enum LazyTspStale {
        case overflow
        case replay(capDeadline: DispatchTime, timer: DispatchSourceTimer)

        func cancelTimer() {
            if case .replay(_, let timer) = self { timer.cancel() }
        }
    }

    struct LazyTspTransfer {
        var needsHeader: Bool
        var targetChildID: String?
        var bytesSent = 0
        var childrenSent = 0
        let softBudgetBytes = 256 * 1024
    }

    final class LazyTspPaneState: @unchecked Sendable {
        var chatSurfaceID: String?
        var chatIncarnation: UInt64?
        var loadedChildIDs = Set<String>()
        var sentBlobIDs = Set<String>()
        var lastLiveUpdateSequence: UInt64 = 0
        var stale: LazyTspStale?
        var activeTransfer: LazyTspTransfer?
        var cancelledWindow: MuxTspWindow?
        var epoch: UInt64 = 0
        var inFlightRPC = false
        var pendingLiveUpdates: [(MuxTspApplied, MuxHolderTspKind)] = []
        var pendingLiveBytes = 0
        var childCapturedThroughSequence: [String: UInt64] = [:]

        func bumpEpoch() {
            epoch &+= 1
            inFlightRPC = false
            pendingLiveUpdates.removeAll(keepingCapacity: false)
            pendingLiveBytes = 0
            childCapturedThroughSequence.removeAll(keepingCapacity: false)
        }

        func dropPendingLiveUpdates(through capturedSeq: UInt64) {
            guard !pendingLiveUpdates.isEmpty else { return }
            pendingLiveUpdates.removeAll { $0.0.updateSequence <= capturedSeq }
            pendingLiveBytes = pendingLiveUpdates.reduce(0) { $0 + $1.0.payload.count }
        }

        func matches(surfaceID: String?, incarnation: UInt64?) -> Bool {
            chatSurfaceID != nil && chatSurfaceID == surfaceID && chatIncarnation == incarnation
        }

        func window(paneID: MuxPaneID, olderCount: Int) -> MuxTspWindow? {
            guard let chatSurfaceID, let chatIncarnation else { return nil }
            return MuxTspWindow(
                paneID: paneID, surfaceID: chatSurfaceID, incarnation: chatIncarnation, olderCount: olderCount
            )
        }

        func cancelTransfer(paneID: MuxPaneID) -> MuxTspWindow? {
            guard activeTransfer != nil else { return nil }
            activeTransfer = nil
            return window(paneID: paneID, olderCount: 0)
        }

        func windowStart(in childIDs: [String]) -> Int {
            loadedChildIDs.formIntersection(childIDs)
            guard !loadedChildIDs.isEmpty else { return childIDs.count }
            return childIDs.firstIndex(where: loadedChildIDs.contains) ?? childIDs.count
        }
    }

    enum ClientRole {
        case handshake
        case gui
        case control
    }

    final class Client: @unchecked Sendable {
        var fd: Int32
        let inputOriginatorID: UInt64
        var role: ClientRole = .handshake
        var supportsWorkspaceSync = false
        var supportsMultiClient = false
        var supportsClipboard = false
        var supportsQueuedInput = false
        var supportsTspWindow = false
        var decoder = MuxFrameDecoder()
        var readSource: DispatchSourceRead?
        var writeSource: DispatchSourceWrite?
        var handshakeTimer: DispatchSourceTimer?
        var closeTimer: DispatchSourceTimer?
        var outbound = Data()
        var outboundFrameLengths: [Int] = []
        var outboundFrameIsPartial = false
        var greeted = false
        var attached = false
        var closed = false
        var closeAfterFlush = false
        var token: UUID?
        var attachReadySent = false
        var pendingPanes = Set<MuxPaneID>()
        var capturingPanes = Set<MuxPaneID>()
        var bootstrapEvents: [MuxPaneID: [BufferedPaneEvent]] = [:]
        var bootstrapEventBytes: [MuxPaneID: Int] = [:]
        var liveEvents: [BufferedPaneEvent] = []
        var liveEventOffset = 0
        var liveTspUpdateIndex = 0
        var pendingLiveFrame: Data?
        var pendingLiveConsumed = 0
        var pendingLiveComplete = false
        var liveBudget = MuxLiveTransferBudget()
        var bootstrapQueue: [MuxPaneID] = []
        var pendingSnapshot: (paneID: MuxPaneID, snapshotID: UUID, generation: UInt64)?
        var activeSpool: CheckpointSpool?
        var subscribedPanes = Set<MuxPaneID>()
        var ephemeralPanes = Set<MuxPaneID>()
        var focusedPanes = Set<MuxPaneID>()
        var visiblePanes = Set<MuxPaneID>()
        var desiredPaneSizes: [MuxPaneID: MuxPaneSize] = [:]
        var lazyTspStates: [MuxPaneID: LazyTspPaneState] = [:]
        var activeFileUploads: [UUID: ActiveFileUpload] = [:]
        var activeFileDownloads: [UUID: ActiveFileDownload] = [:]

        func discardFileTransfers() {
            for upload in activeFileUploads.values { upload.abort() }
            activeFileUploads.removeAll()
            for download in activeFileDownloads.values { download.closeFile() }
            activeFileDownloads.removeAll()
        }

        func lazyTspState(for paneID: MuxPaneID) -> LazyTspPaneState {
            if let state = lazyTspStates[paneID] { return state }
            let state = LazyTspPaneState()
            lazyTspStates[paneID] = state
            return state
        }

        func discardLazyTspStates() {
            for state in lazyTspStates.values { state.stale?.cancelTimer() }
            lazyTspStates.removeAll()
        }

        func discardQueuedState() {
            discardLazyTspStates()
            outbound.removeAll(keepingCapacity: true)
            outboundFrameLengths.removeAll(keepingCapacity: true)
            pendingSnapshot = nil
            activeSpool?.closeFile()
            activeSpool = nil
            bootstrapEvents.removeAll()
            bootstrapEventBytes.removeAll()
            bootstrapQueue.removeAll()
            capturingPanes.removeAll()
            pendingPanes.removeAll()
            liveEvents.removeAll(keepingCapacity: true)
            liveEventOffset = 0
            liveTspUpdateIndex = 0
            pendingLiveFrame = nil
            pendingLiveConsumed = 0
            pendingLiveComplete = false
            liveBudget = MuxLiveTransferBudget()
        }

        init(fd: Int32, inputOriginatorID: UInt64) {
            self.fd = fd
            self.inputOriginatorID = inputOriginatorID
        }
        deinit {
            if fd >= 0 { close(fd) }
        }
    }

    private let endpoint: MuxEndpoint
    private let autoStarted: Bool
    private let programVersion: String
    private let executablePath: String
    private let holderPaths: MuxHolderPaths
    private let queue = DispatchQueue(label: "com.cmlad.cterm.mux.server")
    private var instance = UUID()
    private var lockFD: Int32 = -1
    private var listenerFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    var guiClients: [ObjectIdentifier: Client] = [:]
    private var activeLegacyToken: UUID?
    private var acceptedMultiClientTokens = Set<UUID>()
    var manifest = MuxWorkspaceManifest.empty
    var manifestRevision: UInt64 = 0
    var panes: [MuxPaneID: MuxPaneHandle] = [:]
    private var nextBootstrapGeneration: UInt64 = 0
    private var nextOriginatorID: UInt64 = 1
    private var clientsByOriginatorID: [UInt64: Client] = [:]
    private var paneFocusedState: [MuxPaneID: Bool] = [:]
    private var paneVisibleState: [MuxPaneID: Bool] = [:]
    var panePtyOutputEnabled: [MuxPaneID: Bool] = [:]
    var pendingScreenSubscribes: [MuxPaneID: Int] = [:]
    private var hasAttached = false
    var shuttingDown = false
    private var startupTimer: DispatchSourceTimer?
    private var handshakingClients: [Int32: Client] = [:]
    var controlClients: [ObjectIdentifier: Client] = [:]
    var paneSubscribers: [MuxPaneID: Set<ObjectIdentifier>] = [:]
    var pendingControlMutations: [(owner: ObjectIdentifier?, work: () -> Void)] = []
    var pendingEphemeralRetirements = Set<MuxPaneID>()
    private var ompForkServer: OmpForkServer?
    var forkSocketPath: String? { ompForkServer?.socketPath }
    var inFlightTransaction: MuxWorkspaceTransaction?
    /// True while a workspace commit is retiring panes and publishing results; prevents
    /// subscriber backpressure (`closeClient`) from synchronously reentering pending work.
    var deferControlDrain = false
    private var retentionTimer: DispatchSourceTimer?
    private var closingClients: [ObjectIdentifier: Client] = [:]
    private var metadataTimer: DispatchSourceTimer?
    private var idleTimer: DispatchSourceTimer?
    private var clipboardOwners: [UUID: (paneID: MuxPaneID, clientKey: ObjectIdentifier)] = [:]
    private let stopped = DispatchSemaphore(value: 0)
    static let maxPendingControlMutations = 64

    init(
        endpoint: MuxEndpoint,
        autoStarted: Bool,
        programVersion: String,
        executablePath: String
    ) {
        self.endpoint = endpoint
        self.autoStarted = autoStarted
        self.programVersion = programVersion
        self.executablePath = executablePath
        self.holderPaths = MuxHolderPaths(endpointPath: endpoint.path)
    }

    var activeEphemeralPaneIDs: Set<MuxPaneID> {
        var ids = pendingEphemeralRetirements
        for ctrl in controlClients.values {
            ids.formUnion(ctrl.ephemeralPanes)
        }
        return ids
    }

    func commitDurableState(
        manifest proposedManifest: MuxWorkspaceManifest? = nil,
        revision proposedRevision: UInt64? = nil,
        activeLegacyToken proposedLegacy: UUID?? = nil,
        acceptedMultiClientTokens proposedMulti: Set<UUID>? = nil,
        ephemeralPaneIDs: Set<MuxPaneID>? = nil
    ) throws {
        let targetManifest = proposedManifest ?? manifest
        let targetRevision = proposedRevision ?? manifestRevision
        let targetLegacy = proposedLegacy ?? activeLegacyToken
        let targetMulti = proposedMulti ?? acceptedMultiClientTokens
        let ephemeral = ephemeralPaneIDs ?? activeEphemeralPaneIDs
        let durableManifest = ephemeral.isEmpty ? targetManifest : targetManifest.removing(paneIDs: ephemeral)
        let state = MuxCoordinatorState(
            endpointPath: endpoint.path,
            workspaceInstance: instance,
            manifest: durableManifest,
            manifestRevision: targetRevision,
            activeLegacyToken: targetLegacy,
            acceptedMultiClientTokens: targetMulti.sorted { $0.uuidString < $1.uuidString }
        )
        try state.saveAtomically(to: endpoint.statePath)
    }

    func run() throws {
        try queue.sync { try openEndpoint() }
        installTimers()
        stopped.wait()
    }

    func stop() {
        queue.async { [self] in
            guard !shuttingDown else { return }
            shuttingDown = true
            inFlightTransaction?.cancel()
            inFlightTransaction = nil
            panes.values.forEach { $0.disconnect() }
            for candidate in Array(guiClients.values) { closeClient(candidate) }
            for candidate in Array(controlClients.values) { closeClient(candidate) }
            for candidate in Array(handshakingClients.values) { closeClient(candidate) }
            ompForkServer?.stop()
            ompForkServer = nil
            acceptSource?.cancel(); acceptSource = nil
            if listenerFD >= 0 { close(listenerFD); listenerFD = -1 }
            unlink(endpoint.path)
            if lockFD >= 0 { close(lockFD); lockFD = -1 }
            retentionTimer?.cancel(); metadataTimer?.cancel(); startupTimer?.cancel(); idleTimer?.cancel()
            stopped.signal()
        }
    }

    private func openEndpoint() throws {
        if endpoint.isDefault {
            try FileManager.default.createDirectory(
                atPath: endpoint.parentDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        lockFD = open(endpoint.lockPath, O_CREAT | O_RDWR | O_CLOEXEC, mode_t(0o600))
        guard lockFD >= 0 else { throw ServerError.socket(errno) }
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { throw ServerError.socket(errno) }
        _ = fchmod(lockFD, 0o600)

        try reconcileOnStartup()

        var statBuffer = stat()
        if lstat(endpoint.path, &statBuffer) == 0 {
            guard (statBuffer.st_mode & S_IFMT) == S_IFSOCK else {
                throw ServerError.endpoint("mux endpoint exists and is not a socket: \(endpoint.path)")
            }
            let probe = try socketAddress(endpoint.path)
            let probeFD = socket(AF_UNIX, muxStreamSocketType, 0)
            if probeFD >= 0 {
                defer { close(probeFD) }
                let result = withUnsafePointer(to: probe.address) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        connect(probeFD, $0, probe.length)
                    }
                }
                if result == 0 || errno != ECONNREFUSED {
                    throw ServerError.endpoint("mux endpoint is already active: \(endpoint.path)")
                }
            }
            guard unlink(endpoint.path) == 0 else { throw ServerError.socket(errno) }
        } else if errno != ENOENT {
            throw ServerError.socket(errno)
        }

        listenerFD = socket(AF_UNIX, muxStreamSocketType, 0)
        guard listenerFD >= 0 else { throw ServerError.socket(errno) }
        try configureDescriptor(listenerFD, nonblocking: true)
        muxDisableSigPipe(listenerFD)
        let socket = try socketAddress(endpoint.path)
        let bindResult = withUnsafePointer(to: socket.address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listenerFD, $0, socket.length)
            }
        }
        guard bindResult == 0 else { throw ServerError.socket(errno) }
        guard chmod(endpoint.path, 0o600) == 0 else { throw ServerError.socket(errno) }
        guard listen(listenerFD, 4) == 0 else { throw ServerError.socket(errno) }

        let source = DispatchSource.makeReadSource(fileDescriptor: listenerFD, queue: queue)
        acceptSource = source
        source.setEventHandler { [weak self] in self?.acceptReady() }
        source.resume()

        let forkServer = OmpForkServer(
            socketPath: OmpForkServer.muxSocketPath(for: endpoint)
        ) { [weak self] request, reply in
            guard let self else {
                reply(.error(kind: "failed", message: "cTerm mux is shutting down"))
                return
            }
            self.queue.async {
                self.handleOmpForkRequest(request, reply: reply)
            }
        }
        do {
            try forkServer.start()
            ompForkServer = forkServer
        } catch {
            // Non-fatal: mux still serves panes even if the auxiliary fork socket cannot bind.
            fputs("cterm-mux: OmpForkServer failed to start: \(error.localizedDescription)\n", stderr)
        }
    }

    private func installTimers() {
        let retention = DispatchSource.makeTimerSource(queue: queue)
        retention.schedule(deadline: .now() + 1, repeating: 1)
        retention.setEventHandler { [weak self] in self?.rebalanceRetainedState() }
        retention.resume(); retentionTimer = retention

        let metadata = DispatchSource.makeTimerSource(queue: queue)
        metadata.schedule(deadline: .now() + 0.75, repeating: 0.75)
        metadata.setEventHandler { [weak self] in self?.pollMetadata() }
        metadata.resume(); metadataTimer = metadata

        if autoStarted {
            let startup = DispatchSource.makeTimerSource(queue: queue)
            startup.schedule(deadline: .now() + 15)
            startup.setEventHandler { [weak self] in
                guard let self, !hasAttached, panes.isEmpty else { return }
                stop()
            }
            startup.resume(); startupTimer = startup
        }
    }

    private func reconcileOnStartup() throws {
        try holderPaths.ensureDirectory()
        let loadResult = try MuxCoordinatorState.load(
            from: endpoint.statePath,
            expectedEndpointPath: endpoint.path
        )
        switch loadResult {
        case .missing:
            // Never terminate live holders when state is missing; only unlink confirmed-dead sockets.
            if let entries = try? FileManager.default.contentsOfDirectory(atPath: holderPaths.directory) {
                for entry in entries where entry.hasSuffix(".s") {
                    let path = (holderPaths.directory as NSString).appendingPathComponent(entry)
                    MuxPaneHandle.unlinkIfConfirmedDead(socketPath: path)
                }
            }
            return

        case .loaded(let state):
            final class AdoptResultCollector: @unchecked Sendable {
                private let lock = NSLock()
                private var results: [MuxPaneID: MuxPaneHandle.AdoptResult] = [:]
                func set(_ paneID: MuxPaneID, _ result: MuxPaneHandle.AdoptResult) {
                    lock.lock()
                    results[paneID] = result
                    lock.unlock()
                }
                func get(_ paneID: MuxPaneID) -> MuxPaneHandle.AdoptResult? {
                    lock.lock()
                    defer { lock.unlock() }
                    return results[paneID]
                }
            }
            let paneIDs = state.manifest.paneIDs
            let adoptDeadline = DispatchTime.now() + .milliseconds(1500)
            let collector = AdoptResultCollector()
            let group = DispatchGroup()
            for paneID in paneIDs {
                let path: String
                do {
                    path = try holderPaths.socketPath(for: paneID)
                } catch {
                    collector.set(paneID, .transientFailure(error.localizedDescription))
                    continue
                }
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    let result = MuxPaneHandle.adopt(
                        paneID: paneID,
                        endpointPath: self.endpoint.path,
                        socketPath: path,
                        queue: self.queue,
                        deadline: adoptDeadline
                    )
                    collector.set(paneID, result)
                    group.leave()
                }
            }
            group.wait()

            var adopted: [MuxPaneHandle] = []
            var deadPaneIDs = Set<MuxPaneID>()
            var failureMessage: String?

            for paneID in paneIDs {
                switch collector.get(paneID) {
                case .adopted(let handle):
                    adopted.append(handle)
                case .dead:
                    deadPaneIDs.insert(paneID)
                case .incompatible(let reason):
                    if failureMessage == nil {
                        failureMessage = "incompatible pane holder for \(paneID.rawValue.uuidString): \(reason)"
                    }
                case .transientFailure(let reason):
                    if failureMessage == nil {
                        failureMessage = "could not adopt pane holder for \(paneID.rawValue.uuidString): \(reason)"
                    }
                case nil:
                    if failureMessage == nil {
                        failureMessage = "missing adoption result for \(paneID.rawValue.uuidString)"
                    }
                }
            }

            if let failureMessage {
                for handle in adopted { handle.disconnect() }
                throw ServerError.endpoint(failureMessage)
            }

            for paneID in deadPaneIDs {
                if let path = try? holderPaths.socketPath(for: paneID) {
                    _ = unlink(path)
                }
            }

            let nextManifest = deadPaneIDs.isEmpty
                ? state.manifest
                : state.manifest.removing(paneIDs: deadPaneIDs)
            let nextRevision = deadPaneIDs.isEmpty
                ? state.manifestRevision
                : (state.manifestRevision &+ 1)

            self.instance = state.workspaceInstance
            self.activeLegacyToken = state.activeLegacyToken
            self.acceptedMultiClientTokens = Set(state.acceptedMultiClientTokens)

            if !deadPaneIDs.isEmpty {
                do {
                    try commitDurableState(
                        manifest: nextManifest,
                        revision: nextRevision,
                        activeLegacyToken: self.activeLegacyToken,
                        acceptedMultiClientTokens: self.acceptedMultiClientTokens,
                        ephemeralPaneIDs: []
                    )
                } catch {
                    for handle in adopted { handle.disconnect() }
                    throw error
                }
            }

            self.manifest = nextManifest
            self.manifestRevision = nextRevision
            for handle in adopted {
                handle.attachSources()
                installCallbacks(for: handle)
                if !handle.published {
                    handle.publish()
                }
            }

            // Terminate verified endpoint-owned orphan sockets (e.g. ephemeral panes or post-commit crash).
            let knownIDs = Set(paneIDs)
            if let entries = try? FileManager.default.contentsOfDirectory(atPath: holderPaths.directory) {
                let orphanDeadline = DispatchTime.now() + .milliseconds(500)
                let orphanGroup = DispatchGroup()
                for entry in entries {
                    guard let decodedID = MuxHolderPaths.decodePaneID(entry),
                          !knownIDs.contains(decodedID) else { continue }
                    let path = (holderPaths.directory as NSString).appendingPathComponent(entry)
                    orphanGroup.enter()
                    DispatchQueue.global(qos: .utility).async {
                        MuxPaneHandle.terminateOrphanIfOwned(
                            socketPath: path,
                            expectedEndpointPath: self.endpoint.path,
                            expectedWorkspaceInstance: state.workspaceInstance,
                            expectedPaneID: decodedID,
                            deadline: orphanDeadline
                        )
                        orphanGroup.leave()
                    }
                }
                orphanGroup.wait()
            }
        }
    }

    private func acceptReady() {
        while true {
            let fd = accept(listenerFD, nil, nil)
            if fd < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
                if errno == EINTR { continue }
                return
            }
            do {
                try configureDescriptor(fd, nonblocking: true)
            } catch {
                close(fd)
                continue
            }
            muxDisableSigPipe(fd)
            let origID = nextOriginatorID
            nextOriginatorID &+= 1
            if nextOriginatorID == 0 { nextOriginatorID = 1 }
            let newClient = Client(fd: fd, inputOriginatorID: origID)
            clientsByOriginatorID[origID] = newClient
            handshakingClients[fd] = newClient
            armRead(newClient)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            newClient.handshakeTimer = timer
            timer.schedule(deadline: .now() + 5)
            timer.setEventHandler { [weak self, weak newClient] in
                guard let self, let newClient, !newClient.attached else { return }
                self.closeClient(newClient)
            }
            timer.resume()
        }
    }

    private func armRead(_ candidate: Client) {
        let source = DispatchSource.makeReadSource(fileDescriptor: candidate.fd, queue: queue)
        candidate.readSource = source
        source.setEventHandler { [weak self, candidate] in
            guard let self, !candidate.closed else { return }
            readReady(candidate)
        }
        source.resume()
    }

    private func readReady(_ candidate: Client) {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = recv(candidate.fd, &buffer, buffer.count, 0)
            if count > 0 {
                do {
                    let frames = try candidate.decoder.append(Data(buffer.prefix(count)))
                    try process(frames, for: candidate)
                } catch {
                    sendThenClose(
                        .error(MuxErrorPayload(code: "protocol", message: error.localizedDescription)),
                        to: candidate
                    )
                    return
                }
                continue
            }
            if count == 0 {
                closeClient(candidate)
                return
            }
            if errno == EAGAIN || errno == EWOULDBLOCK { return }
            if errno == EINTR { continue }
            closeClient(candidate)
            return
        }
    }

    private func process(_ frames: [MuxFrame], for candidate: Client) throws {
        for frame in frames {
            try handle(frame, from: candidate)
        }
    }

    private func handle(_ frame: MuxFrame, from candidate: Client) throws {
        if frame.tag == MuxFrameTag.paneInterrupt.rawValue {
            guard candidate.attached, candidate.role == .gui, candidate.supportsQueuedInput,
                  guiClients[ObjectIdentifier(candidate)] === candidate else { return }
            let (paneID, _, bytes) = try MuxFrameEncoder.decodePaneBytes(frame.payload)
            guard bytes.count == 1, bytes.first == 0x03 else {
                throw ServerError.protocolFailure("invalid pane interrupt")
            }
            panes[paneID]?.interrupt(bytes)
            return
        }
        if frame.tag == MuxFrameTag.paneInput.rawValue {
            guard candidate.attached,
                  (candidate.role == .gui && guiClients[ObjectIdentifier(candidate)] === candidate)
                      || candidate.role == .control else { return }
            let (paneID, _, bytes) = try MuxFrameEncoder.decodePaneBytes(frame.payload)
            let queued = candidate.role == .gui && candidate.supportsQueuedInput
            guard let pane = panes[paneID] else {
                if candidate.role == .control, !bytes.isEmpty {
                    send(.error(MuxErrorPayload(
                        code: "paneClosed",
                        message: "pane closed before input was delivered"
                    )), to: candidate)
                }
                return
            }
            pane.input(bytes, queued: queued, originatorID: candidate.inputOriginatorID)
            return
        }
        if frame.tag == MuxFrameTag.fileChunk.rawValue {
            guard candidate.attached, candidate.role == .control else { return }
            let (transferID, offset, bytes) = try MuxFrameEncoder.decodeFileChunk(frame.payload)
            handleControlFileChunk(transferID: transferID, offset: offset, bytes: bytes, from: candidate)
            return
        }
        guard frame.tag == MuxFrameTag.control.rawValue else { return }
        let message = try MuxFrameEncoder.decodeControl(frame.payload)
        if !candidate.greeted {
            guard case .clientHello(let major, let capabilities) = message else {
                throw ServerError.protocolFailure("client hello required")
            }
            guard major == MuxProtocolVersion.major else {
                sendThenClose(
                    .attachRejected(MuxErrorPayload(
                        code: "version",
                        message: "unsupported mux protocol \(major)"
                    )),
                    to: candidate
                )
                return
            }
            candidate.greeted = true
            candidate.supportsWorkspaceSync = capabilities?.contains(MuxCapability.workspaceSync) == true
            candidate.supportsMultiClient = capabilities?.contains(MuxCapability.multiClient) == true
            candidate.supportsClipboard = capabilities?.contains(MuxCapability.clipboard) == true
            candidate.supportsQueuedInput = capabilities?.contains(MuxCapability.queuedInput) == true
            candidate.supportsTspWindow = capabilities?.contains(MuxCapability.tspWindow) == true
            var serverCapabilities = [
                MuxCapability.control,
                MuxCapability.workspaceSync,
                MuxCapability.multiClient,
                MuxCapability.clipboard,
                MuxCapability.queuedInput,
                MuxCapability.tspWindow,
                MuxCapability.fileTransfer,
            ]
            if ompForkServer != nil {
                serverCapabilities.append(MuxCapability.ompFork)
            }
            send(
                .serverHello(
                    major: MuxProtocolVersion.major,
                    instance: instance,
                    build: MuxProtocolVersion.daemonBuildTag,
                    capabilities: serverCapabilities
                ),
                to: candidate
            )
            return
        }
        if case .attach(let kind, let token) = message {
            guard candidate.role == .handshake else {
                send(.attachRejected(MuxErrorPayload(
                    code: "protocol",
                    message: candidate.role == .control
                        ? "control connection cannot attach as GUI viewer"
                        : "viewer is already attached"
                )), to: candidate)
                return
            }
            authorize(candidate, kind: kind, token: token)
            return
        }
        if case .controlAttach(let requestID) = message {
            authorizeControl(candidate, requestID: requestID)
            return
        }
        if candidate.attached, candidate.role == .control {
            handleControlMessage(message, from: candidate)
            return
        }
        guard candidate.attached,
              candidate.role == .gui,
              guiClients[ObjectIdentifier(candidate)] === candidate else { return }
        switch message {
        case .detach(let finalManifest, let baseRevision):
            var proposedManifest = manifest
            if !candidate.supportsMultiClient,
               guiClients.count == 1,
               (baseRevision == nil || baseRevision == manifestRevision),
               validLayout(finalManifest) {
                proposedManifest = finalManifest
            }
            var proposedMulti = acceptedMultiClientTokens
            if let token = candidate.token {
                proposedMulti.remove(token)
            }
            if (try? commitDurableState(
                manifest: proposedManifest,
                acceptedMultiClientTokens: proposedMulti
            )) != nil {
                manifest = proposedManifest
                acceptedMultiClientTokens = proposedMulti
            }
            closeClient(candidate)
        case .layoutUpdate(let next, let baseRevision):
            // In multi-client mode, shared layout edits travel through acknowledged
            // `structuralCommit`; `layoutUpdate` persists local state only when a single
            // viewer is attached.
            guard guiClients.count == 1,
                  inFlightTransaction == nil,
                  baseRevision == nil || baseRevision == manifestRevision,
                  validLayout(next) else { return }
            guard (try? commitDurableState(manifest: next)) != nil else { return }
            manifest = next
        case .structuralCommit(let commit):
            applyStructuralCommit(commit, client: candidate)
        case .paneBootstrapReady(let paneID, let generation):
            guard candidate.activeSpool?.paneID == paneID,
                  candidate.activeSpool?.generation == generation else { return }
            candidate.pendingPanes.remove(paneID)
            candidate.capturingPanes.remove(paneID)
            candidate.activeSpool = nil
            flushBootstrapEvents(for: paneID, to: candidate)
            startNextBootstrap(for: candidate)
            finishAttachIfReady(candidate)
        case .paneResize(let paneID, let size):
            handlePaneResize(paneID: paneID, size: size, from: candidate)
        case .paneFocus(let paneID, let focused):
            handlePaneFocus(paneID: paneID, focused: focused, from: candidate)
        case .paneClear(let paneID, let kind):
            panes[paneID]?.clear(kind)
            for gui in Array(guiClients.values) where gui.attached && !gui.closed {
                sendPaneMessage(.paneClearApplied(paneID: paneID, kind: kind), paneID: paneID, to: gui)
            }
        case .tspInteraction(let interaction):
            panes[interaction.paneID]?.handleTspInteraction(interaction, queued: candidate.supportsQueuedInput)
        case .tspRendered(var rendered):
            if candidate.supportsTspWindow {
                rendered.updateSequence = min(
                    rendered.updateSequence,
                    candidate.lazyTspStates[rendered.paneID]?.lastLiveUpdateSequence ?? 0
                )
            }
            panes[rendered.paneID]?.tspRendered(rendered)
        case .tspLoadHistory(let request):
            loadLazyTspHistory(request, for: candidate)
        case .tspSearch(let request):
            searchLazyTspHistory(request, for: candidate)
        case .paneVisibility(let paneID, let visible):
            handlePaneVisibility(paneID: paneID, visible: visible, from: candidate)
        case .clipboardChunk(let chunk):
            guard let owner = clipboardOwners[chunk.requestID],
                  owner.clientKey == ObjectIdentifier(candidate) else { return }
            panes[owner.paneID]?.appendClipboardResponse(chunk)
        case .clipboardResponse(let response):
            guard let owner = clipboardOwners[response.requestID],
                  owner.clientKey == ObjectIdentifier(candidate) else { return }
            clipboardOwners.removeValue(forKey: response.requestID)
            panes[owner.paneID]?.completeClipboard(requestID: response.requestID, response: response)
        default: break
        }
    }

    private func handlePaneResize(paneID: MuxPaneID, size: MuxPaneSize, from candidate: Client) {
        candidate.desiredPaneSizes[paneID] = size
        guard let pane = panes[paneID] else {
            sendPaneMessage(.paneResizeApplied(paneID: paneID, size: size), paneID: paneID, to: candidate)
            return
        }
        // Legacy single-client viewers (and tests) may send paneResize without paneVisibility.
        if !candidate.supportsMultiClient, guiClients.count == 1, candidate.visiblePanes.isEmpty {
            pane.resize(size)
            sendPaneMessage(.paneResizeApplied(paneID: paneID, size: size), paneID: paneID, to: candidate)
            return
        }
        if !recomputePaneSize(for: paneID, broadcast: true) {
            sendPaneMessage(.paneResizeApplied(paneID: paneID, size: pane.size), paneID: paneID, to: candidate)
        }
    }

    private func handlePaneFocus(paneID: MuxPaneID, focused: Bool, from candidate: Client) {
        if focused {
            candidate.focusedPanes.insert(paneID)
        } else {
            candidate.focusedPanes.remove(paneID)
        }
        syncAggregatedFocus(for: paneID)
    }

    private func handlePaneVisibility(paneID: MuxPaneID, visible: Bool, from candidate: Client) {
        if visible {
            candidate.visiblePanes.insert(paneID)
        } else {
            candidate.visiblePanes.remove(paneID)
        }
        syncAggregatedVisibility(for: paneID)
        _ = recomputePaneSize(for: paneID, broadcast: true)
    }

    private func syncAggregatedFocus(for paneID: MuxPaneID) {
        guard let pane = panes[paneID] else {
            paneFocusedState.removeValue(forKey: paneID)
            return
        }
        let anyFocused = guiClients.values.contains { $0.attached && !$0.closed && $0.focusedPanes.contains(paneID) }
        if paneFocusedState[paneID] != anyFocused {
            paneFocusedState[paneID] = anyFocused
            pane.setFocus(anyFocused)
        }
    }

    private func syncAggregatedVisibility(for paneID: MuxPaneID) {
        guard let pane = panes[paneID] else {
            paneVisibleState.removeValue(forKey: paneID)
            return
        }
        let anyVisible = guiClients.values.contains { gui in
            guard gui.attached, !gui.closed, gui.visiblePanes.contains(paneID) else { return false }
            if gui.supportsTspWindow {
                if gui.pendingPanes.contains(paneID) { return false }
                if let state = gui.lazyTspStates[paneID],
                   state.stale != nil || state.activeTransfer?.needsHeader == true {
                    return false
                }
            }
            return true
        }
        if paneVisibleState[paneID] != anyVisible {
            paneVisibleState[paneID] = anyVisible
            pane.setVisibility(anyVisible)
        }
    }

    func syncPtyOutputSubscription(for paneID: MuxPaneID) {
        guard let pane = panes[paneID] else {
            panePtyOutputEnabled.removeValue(forKey: paneID)
            return
        }
        let needed = !(paneSubscribers[paneID]?.isEmpty ?? true) || (pendingScreenSubscribes[paneID] ?? 0) > 0
        if panePtyOutputEnabled[paneID] != needed {
            panePtyOutputEnabled[paneID] = needed
            pane.setPtyOutputEnabled(needed)
        }
    }

    /// Recomputes smallest-visible `(rows, columns)` across attached GUI clients displaying `paneID`.
    /// Returns `true` if `pane.resize` was applied and broadcast to all attached GUI clients.
    @discardableResult
    private func recomputePaneSize(for paneID: MuxPaneID, broadcast: Bool) -> Bool {
        guard let pane = panes[paneID] else { return false }
        let visibleSizes: [MuxPaneSize] = guiClients.values.compactMap { gui in
            guard gui.attached, !gui.closed, gui.visiblePanes.contains(paneID) else { return nil }
            return gui.desiredPaneSizes[paneID]
        }
        guard !visibleSizes.isEmpty else { return false }
        let minRows = visibleSizes.map(\.rows).min()!
        let minCols = visibleSizes.map(\.columns).min()!
        let reference = visibleSizes.first(where: { $0.columns == minCols }) ?? visibleSizes[0]
        let effective = MuxPaneSize(
            rows: minRows,
            columns: minCols,
            cellWidthPixels: reference.cellWidthPixels,
            cellHeightPixels: reference.cellHeightPixels,
            cellWidthPoints: reference.cellWidthPoints,
            cellHeightPoints: reference.cellHeightPoints
        )
        let dimensionsChanged = pane.size.rows != effective.rows || pane.size.columns != effective.columns
        let metricsChangedWhenSolo = visibleSizes.count == 1 && pane.size != effective
        guard dimensionsChanged || metricsChangedWhenSolo else { return false }
        pane.resize(effective)
        if broadcast {
            for gui in Array(guiClients.values) where gui.attached && !gui.closed {
                sendPaneMessage(.paneResizeApplied(paneID: paneID, size: effective), paneID: paneID, to: gui)
            }
        }
        return true
    }

    private func quickOmpPaneIDs(in targetManifest: MuxWorkspaceManifest) -> Set<MuxPaneID> {
        Set(
            targetManifest.windows
                .filter { $0.isQuickOmp == true }
                .flatMap(\.tabs)
                .flatMap { $0.root.paneIDs }
        )
    }

    private func authorize(_ candidate: Client, kind: MuxAttachKind, token: UUID) {
        if !candidate.supportsWorkspaceSync && hasActiveEphemeralLeases {
            sendThenClose(
                .attachRejected(MuxErrorPayload(
                    code: "viewerUnsupported",
                    message: "attached GUI must support workspaceSync while ephemeral control panes are active"
                )),
                to: candidate
            )
            return
        }

        let liveLegacyClients = guiClients.values.filter { !$0.supportsMultiClient }
        var proposedLegacyToken = activeLegacyToken
        var proposedMultiTokens = acceptedMultiClientTokens
        var proposedManifest = manifest
        var proposedRevision = manifestRevision
        var quickPanesToRetire = Set<MuxPaneID>()
        var displaceClients: [Client] = []
        var closeClients: [Client] = []

        if !candidate.supportsMultiClient {
            if kind == .resume {
                guard token == activeLegacyToken else {
                    sendThenClose(
                        .attachRejected(MuxErrorPayload(
                            code: "displaced",
                            message: "attachment is no longer current"
                        )),
                        to: candidate
                    )
                    return
                }
                closeClients = Array(guiClients.values).filter { $0 !== candidate }
            } else {
                proposedLegacyToken = token
                proposedMultiTokens.removeAll()
                displaceClients = Array(guiClients.values).filter { $0 !== candidate }
            }
        } else if !liveLegacyClients.isEmpty {
            if kind == .resume {
                sendThenClose(
                    .attachRejected(MuxErrorPayload(
                        code: "displaced",
                        message: "attachment is no longer current"
                    )),
                    to: candidate
                )
                return
            }
            proposedLegacyToken = nil
            proposedMultiTokens.insert(token)
            displaceClients = Array(guiClients.values).filter { $0 !== candidate }
        } else {
            if kind == .resume {
                guard acceptedMultiClientTokens.contains(token) else {
                    sendThenClose(
                        .attachRejected(MuxErrorPayload(
                            code: "displaced",
                            message: "attachment is no longer current"
                        )),
                        to: candidate
                    )
                    return
                }
                closeClients = Array(guiClients.values).filter { $0.token == token && $0 !== candidate }
            } else {
                proposedLegacyToken = nil
                proposedMultiTokens.insert(token)
                closeClients = Array(guiClients.values).filter { $0.token == token && $0 !== candidate }
                if guiClients.isEmpty {
                    let quickIDs = quickOmpPaneIDs(in: manifest)
                    if !quickIDs.isEmpty {
                        quickPanesToRetire = quickIDs
                        proposedManifest = manifest.removing(paneIDs: quickIDs)
                        proposedRevision = manifestRevision &+ 1
                    }
                }
            }
        }

        let stateChanged = proposedLegacyToken != activeLegacyToken
            || proposedMultiTokens != acceptedMultiClientTokens
            || !quickPanesToRetire.isEmpty
        if stateChanged {
            do {
                try commitDurableState(
                    manifest: proposedManifest,
                    revision: proposedRevision,
                    activeLegacyToken: .some(proposedLegacyToken),
                    acceptedMultiClientTokens: proposedMultiTokens
                )
            } catch {
                sendThenClose(
                    .attachRejected(MuxErrorPayload(
                        code: "statePersist",
                        message: error.localizedDescription
                    )),
                    to: candidate
                )
                return
            }
        }

        activeLegacyToken = proposedLegacyToken
        acceptedMultiClientTokens = proposedMultiTokens
        for previous in displaceClients {
            sendThenClose(.displaced, to: previous, discardQueued: true)
        }
        for existing in closeClients {
            closeClient(existing)
        }
        if !quickPanesToRetire.isEmpty {
            manifest = proposedManifest
            manifestRevision = proposedRevision
            _ = retirePanes(quickPanesToRetire)
        }

        handshakingClients.removeValue(forKey: candidate.fd)
        candidate.handshakeTimer?.cancel()
        candidate.handshakeTimer = nil
        idleTimer?.cancel()
        idleTimer = nil
        candidate.role = .gui
        candidate.token = token
        candidate.attached = true
        guiClients[ObjectIdentifier(candidate)] = candidate
        hasAttached = true
        startupTimer?.cancel(); startupTimer = nil
        candidate.attachReadySent = false
        send(.attachManifest(manifest, revision: manifestRevision), to: candidate)
        bootstrapAll(to: candidate)
    }

    private func authorizeControl(_ candidate: Client, requestID: UUID) {
        if candidate.role == .control, candidate.attached {
            send(.controlOk(requestID: requestID), to: candidate)
            return
        }
        guard candidate.role == .handshake else {
            send(.controlError(
                requestID: requestID,
                error: MuxErrorPayload(code: "protocol", message: "client is already attached as a viewer")
            ), to: candidate)
            return
        }
        handshakingClients.removeValue(forKey: candidate.fd)
        candidate.handshakeTimer?.cancel()
        candidate.handshakeTimer = nil
        idleTimer?.cancel()
        idleTimer = nil
        startupTimer?.cancel()
        startupTimer = nil
        candidate.role = .control
        candidate.attached = true
        hasAttached = true
        controlClients[ObjectIdentifier(candidate)] = candidate
        send(.controlOk(requestID: requestID), to: candidate)
    }

    private func bootstrapAll(to candidate: Client) {
        candidate.bootstrapQueue = manifest.paneIDs.filter { panes[$0] != nil }
        candidate.pendingPanes = Set(candidate.bootstrapQueue)
        guard !candidate.bootstrapQueue.isEmpty else { return }
        startNextBootstrap(for: candidate)
    }

    private func finishAttachIfReady(_ candidate: Client) {
        guard !candidate.attachReadySent,
              candidate.pendingPanes.isEmpty,
              candidate.activeSpool == nil,
              candidate.pendingSnapshot == nil else { return }
        candidate.attachReadySent = true
        send(.attachReady, to: candidate)
    }

    func startNextBootstrap(for candidate: Client) {
        guard candidate.activeSpool == nil,
              candidate.pendingSnapshot == nil,
              !candidate.bootstrapQueue.isEmpty else { return }
        let id = candidate.bootstrapQueue.removeFirst()
        guard let pane = panes[id] else {
            candidate.pendingPanes.remove(id)
            startNextBootstrap(for: candidate)
            finishAttachIfReady(candidate)
            return
        }
        if pane.linkState == .dead {
            candidate.pendingPanes.remove(id)
            send(
                .paneExit(
                    paneID: id,
                    status: pane.exitedStatus ?? -1,
                    keepOpen: pane.shouldRetainInViewerOnExit ? true : nil
                ),
                to: candidate
            )
            startNextBootstrap(for: candidate)
            finishAttachIfReady(candidate)
            return
        }
        nextBootstrapGeneration &+= 1
        let generation = nextBootstrapGeneration
        let snapshotID = UUID()
        candidate.pendingSnapshot = (paneID: id, snapshotID: snapshotID, generation: generation)
        let includeLegacyTsp = !candidate.supportsTspWindow
        pane.requestSnapshot(snapshotID: snapshotID, includeLegacyTsp: includeLegacyTsp) { [weak self, weak candidate, weak pane] result in
            guard let self, let candidate else {
                if case .success(let snap) = result, snap.checkpointFD >= 0 { close(snap.checkpointFD) }
                if includeLegacyTsp { pane?.cancelLegacyTsp(snapshotID: snapshotID) }
                return
            }
            guard !candidate.closed,
                  candidate.pendingSnapshot?.snapshotID == snapshotID,
                  candidate.pendingSnapshot?.paneID == id else {
                if case .success(let snap) = result, snap.checkpointFD >= 0 { close(snap.checkpointFD) }
                if includeLegacyTsp { pane?.cancelLegacyTsp(snapshotID: snapshotID) }
                return
            }
            candidate.pendingSnapshot = nil
            guard let pane, self.panes[id] === pane else {
                if case .success(let snap) = result, snap.checkpointFD >= 0 { close(snap.checkpointFD) }
                if includeLegacyTsp { pane?.cancelLegacyTsp(snapshotID: snapshotID) }
                candidate.pendingPanes.remove(id)
                self.startNextBootstrap(for: candidate)
                self.finishAttachIfReady(candidate)
                return
            }
            switch result {
            case .success(let snap):
                self.send(.paneBootstrapBegin(paneID: id, generation: generation), to: candidate)
                self.send(.paneReset(paneID: id, generation: generation), to: candidate)
                self.send(.paneBootstrapGrid(paneID: id, generation: generation, size: snap.size), to: candidate)
                candidate.capturingPanes.insert(id)
                candidate.activeSpool = CheckpointSpool(
                    fd: snap.checkpointFD,
                    paneID: id,
                    generation: generation,
                    snapshotID: snapshotID,
                    metadata: snap.metadata,
                    exitStatus: snap.exitStatus,
                    shouldRetainInViewerOnExit: snap.shouldRetainInViewerOnExit,
                    hasLegacyTsp: snap.hasLegacyTsp,
                    headerEventsRemaining: candidate.liveEvents.count
                )
                self.drainCheckpoint(for: candidate)
            case .failure(let error):
                if pane.linkState == .dead {
                    candidate.pendingPanes.remove(id)
                    self.send(
                        .paneExit(
                            paneID: id,
                            status: pane.exitedStatus ?? -1,
                            keepOpen: pane.shouldRetainInViewerOnExit ? true : nil
                        ),
                        to: candidate
                    )
                    self.startNextBootstrap(for: candidate)
                    self.finishAttachIfReady(candidate)
                } else if pane.linkState == .reconnecting {
                    // Holder reconnect will re-enqueue bootstrap via onHolderReconnected.
                    self.startNextBootstrap(for: candidate)
                } else {
                    self.send(.error(MuxErrorPayload(code: "bootstrap", message: error.localizedDescription)), to: candidate)
                    self.closeClient(candidate)
                }
            }
        }
    }

    private func drainCheckpoint(for candidate: Client) {
        guard let spool = candidate.activeSpool,
              let pane = panes[spool.paneID],
              spool.headerEventsRemaining == 0 else { return }
        let hasWaitingLive = !candidate.liveEvents.isEmpty
        // Reserve space already accounted for in `liveBudget.waitingBytes` so checkpoint chunks
        // never consume capacity promised to queued live events and trigger spurious disconnects.
        let budgetCeiling = max(0, MuxLimits.serverQueueBytes - candidate.liveBudget.waitingBytes)
        if spool.fd >= 0 {
            while true {
                let headroom = budgetCeiling - candidate.outbound.count - 64
                guard headroom > 0 else { break }
                let maxRead = min(spool.readBuffer.count, headroom)
                let count = read(spool.fd, &spool.readBuffer, maxRead)
                if count > 0 {
                    do {
                        enqueue(try MuxFrameEncoder.paneBytes(
                            tag: .paneCheckpoint, paneID: spool.paneID,
                            generation: spool.generation,
                            bytes: Data(spool.readBuffer.prefix(count))
                        ), to: candidate)
                    } catch { closeClient(candidate); return }
                    // When other panes have live events waiting, yield after one chunk so
                    // `pumpLiveEvents` interleaves cleanly instead of starving behind large spools.
                    if hasWaitingLive { return }
                    continue
                }
                if count < 0, errno == EINTR { continue }
                if count < 0 { closeClient(candidate); return }
                spool.closeFile()
                break
            }
        }
        guard spool.fd < 0, !spool.trailerSent else { return }
        if spool.hasLegacyTsp && !spool.tspExhausted {
            guard !spool.waitingForLegacyTsp, candidate.liveEvents.isEmpty else { return }
            spool.waitingForLegacyTsp = true
            let snapshotID = spool.snapshotID
            pane.requestNextLegacyTsp(snapshotID: snapshotID) { [weak self, weak candidate] result in
                guard let self, let candidate, !candidate.closed,
                      let active = candidate.activeSpool,
                      active.snapshotID == snapshotID else { return }
                active.waitingForLegacyTsp = false
                switch result {
                case .success(let update?):
                    self.sendTspApplied(update, to: candidate)
                case .success(nil):
                    active.tspExhausted = true
                    self.drainCheckpoint(for: candidate)
                case .failure:
                    active.tspExhausted = true
                    self.drainCheckpoint(for: candidate)
                }
            }
            return
        }
        if spool.hasLegacyTsp {
            guard candidate.liveEvents.isEmpty else { return }
        }
        do {
            var trailerFrames: [Data] = [
                try MuxFrameEncoder.control(.paneProcessSnapshot(paneID: pane.id, metadata: spool.metadata)),
            ]
            if let status = spool.exitStatus {
                trailerFrames.append(try MuxFrameEncoder.control(
                    .paneExit(paneID: pane.id, status: status, keepOpen: spool.shouldRetainInViewerOnExit ? true : nil)
                ))
            }
            trailerFrames.append(try MuxFrameEncoder.control(
                .paneBootstrapEnd(paneID: pane.id, generation: spool.generation)
            ))
            let trailerBytes = trailerFrames.reduce(0) { $0 + $1.count }
            guard candidate.outbound.count + trailerBytes <= budgetCeiling else { return }
            spool.trailerSent = true
            for frame in trailerFrames {
                enqueue(frame, to: candidate)
            }
        } catch {
            closeClient(candidate)
        }
    }

    private func restartBootstrapAfterContinuation(for paneID: MuxPaneID) {
        guard panes[paneID] != nil else { return }
        for gui in Array(guiClients.values) where gui.attached && !gui.closed {
            if let pending = gui.pendingSnapshot, pending.paneID == paneID {
                if !gui.supportsTspWindow {
                    panes[paneID]?.cancelLegacyTsp(snapshotID: pending.snapshotID)
                }
                gui.pendingSnapshot = nil
            }
            if let spool = gui.activeSpool, spool.paneID == paneID {
                if spool.hasLegacyTsp && !spool.tspExhausted {
                    panes[paneID]?.cancelLegacyTsp(snapshotID: spool.snapshotID)
                }
                spool.closeFile()
                gui.activeSpool = nil
            }
            gui.bootstrapQueue.removeAll { $0 == paneID }
            gui.bootstrapQueue.insert(paneID, at: 0)
            gui.pendingPanes.insert(paneID)
            if let state = gui.lazyTspStates[paneID] {
                state.stale?.cancelTimer()
                state.stale = nil
                state.activeTransfer = nil
                state.cancelledWindow = nil
                state.bumpEpoch()
            }
            gui.capturingPanes.remove(paneID)
            gui.bootstrapEvents.removeValue(forKey: paneID)
            gui.bootstrapEventBytes.removeValue(forKey: paneID)
            syncAggregatedVisibility(for: paneID)
            startNextBootstrap(for: gui)
        }
    }

    func runWorkspaceTransaction(
        commit: MuxStructuralCommit,
        originatingClient: Client? = nil,
        capturePrePublish: Bool = false,
        retainAfterExit: Bool = false,
        completion: @escaping @Sendable (Result<[MuxPaneHandle], Error>) -> Void
    ) {
        let muxSocketPath = endpoint.isDefault ? nil : endpoint.path
        let transaction = MuxWorkspaceTransaction(
            queue: queue,
            oldManifest: manifest,
            existingPaneIDs: Set(panes.keys),
            commit: commit,
            launch: { [weak self, weak originatingClient] launch, launchCompletion in
                guard let self else { return nil }
                var launch = launch
                if launch.forkSocketPath == nil, let forkSocketPath = self.forkSocketPath {
                    launch.forkSocketPath = forkSocketPath
                }
                if let size = originatingClient?.desiredPaneSizes[launch.paneID]
                    ?? self.guiClients.values.compactMap({ $0.desiredPaneSizes[launch.paneID] }).first {
                    launch.initialSize = size
                }
                let inherited = launch.workingDirectory == nil
                    ? launch.inheritWorkingDirectoryFrom.flatMap { self.panes[$0]?.metadata.workingDirectory }
                    : nil
                let socketPath: String
                do {
                    try self.holderPaths.ensureDirectory()
                    socketPath = try self.holderPaths.socketPath(for: launch.paneID)
                } catch {
                    launchCompletion(.failure(error))
                    return nil
                }
                let op = MuxPaneHandle.stage(
                    executablePath: self.executablePath,
                    endpointPath: self.endpoint.path,
                    workspaceInstance: self.instance,
                    socketPath: socketPath,
                    launch: launch,
                    inheritedWorkingDirectory: inherited,
                    programVersion: self.programVersion,
                    muxSocketPath: muxSocketPath,
                    capturePrePublish: capturePrePublish,
                    retainAfterExit: retainAfterExit,
                    queue: self.queue
                ) { result in
                    switch result {
                    case .success(let pane):
                        launchCompletion(.success(MuxStagedPane(id: pane.id, value: pane) { pane.terminate() }))
                    case .failure(let error):
                        launchCompletion(.failure(error))
                    }
                }
                return { op.cancel() }
            },
            completion: { [weak self] result in
                guard let self else { return }
                self.withControlDrainDeferred {
                    switch result {
                    case .failure(let error):
                        completion(.failure(error))
                    case .success(let staged):
                        let stagedPanes = staged.compactMap { $0.value as? MuxPaneHandle }
                        completion(.success(stagedPanes))
                    }
                    self.inFlightTransaction = nil
                }
            }
        )
        inFlightTransaction = transaction
        transaction.start()
    }

    private func applyStructuralCommit(_ commit: MuxStructuralCommit, client candidate: Client) {
        guard inFlightTransaction == nil else {
            send(.structuralResult(
                id: commit.id,
                manifest: manifest,
                error: MuxErrorPayload(code: "commitBusy", message: "another structural commit is in progress"),
                revision: manifestRevision
            ), to: candidate)
            return
        }
        if let baseRevision = commit.baseRevision, baseRevision != manifestRevision {
            send(.structuralResult(
                id: commit.id,
                manifest: manifest,
                error: MuxErrorPayload(
                    code: "staleManifest",
                    message: "workspace revision \(baseRevision) is stale (current \(manifestRevision))"
                ),
                revision: manifestRevision
            ), to: candidate)
            return
        }
        guard manifestFitsProtocolFrame(commit.manifest) else {
            send(.structuralResult(
                id: commit.id,
                manifest: manifest,
                error: MuxErrorPayload(
                    code: "manifestTooLarge",
                    message: "workspace manifest would exceed protocol frame limit"
                ),
                revision: manifestRevision
            ), to: candidate)
            return
        }
        runWorkspaceTransaction(
            commit: commit,
            originatingClient: candidate,
            capturePrePublish: false
        ) { [weak self, candidate] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                if !candidate.closed {
                    self.send(.structuralResult(
                        id: commit.id,
                        manifest: self.manifest,
                        error: MuxErrorPayload(code: "commit", message: error.localizedDescription),
                        revision: self.manifestRevision
                    ), to: candidate)
                }
            case .success(let stagedPanes):
                let nextRevision = self.manifestRevision &+ 1
                let destroySet = Set(commit.destroy)
                do {
                    try self.commitDurableState(
                        manifest: commit.manifest,
                        revision: nextRevision,
                        ephemeralPaneIDs: self.activeEphemeralPaneIDs.subtracting(destroySet)
                    )
                } catch {
                    for pane in stagedPanes { pane.terminate() }
                    if !candidate.closed {
                        self.send(.structuralResult(
                            id: commit.id,
                            manifest: self.manifest,
                            error: MuxErrorPayload(code: "statePersist", message: error.localizedDescription),
                            revision: self.manifestRevision
                        ), to: candidate)
                    }
                    return
                }
                for pane in stagedPanes {
                    self.installCallbacks(for: pane)
                }
                self.manifest = commit.manifest
                self.manifestRevision = nextRevision
                let retiredClients = self.retirePanes(destroySet, deferBootstrapAdvance: true)
                let created = stagedPanes.map(\.id)
                let originatorKey = ObjectIdentifier(candidate)
                if self.guiClients[originatorKey] === candidate, !candidate.closed {
                    self.send(.structuralResult(
                        id: commit.id,
                        manifest: self.manifest,
                        error: nil,
                        revision: self.manifestRevision
                    ), to: candidate)
                }
                var activeGUIs: [Client] = []
                for gui in Array(self.guiClients.values) where gui.attached && !gui.closed {
                    if gui !== candidate {
                        if gui.supportsWorkspaceSync {
                            self.send(
                                .workspaceSync(manifest: self.manifest, revision: self.manifestRevision),
                                to: gui
                            )
                        } else {
                            self.closeClient(gui)
                            continue
                        }
                    }
                    if !created.isEmpty {
                        gui.pendingPanes.formUnion(created)
                        gui.bootstrapQueue.append(contentsOf: created)
                    }
                    activeGUIs.append(gui)
                }
                // Publish before requesting GUI snapshots so `.publish` precedes `.requestSnapshot`
                // on the holder's FIFO command stream (preventing pre-publish output gaps).
                for pane in stagedPanes {
                    pane.publish()
                }
                for gui in activeGUIs where !gui.closed {
                    self.startNextBootstrap(for: gui)
                    if retiredClients.contains(ObjectIdentifier(gui)) {
                        self.finishAttachIfReady(gui)
                    }
                }
                self.scheduleIdleExitIfNeeded()
            }
        }
    }

    @discardableResult
    private func retireBootstrap(for paneID: MuxPaneID, from candidate: Client) -> Bool {
        let wasPendingSnap = candidate.pendingSnapshot?.paneID == paneID
        if wasPendingSnap, let pending = candidate.pendingSnapshot {
            if !candidate.supportsTspWindow {
                panes[paneID]?.cancelLegacyTsp(snapshotID: pending.snapshotID)
            }
            candidate.pendingSnapshot = nil
        }
        let wasSpool = candidate.activeSpool?.paneID == paneID
        if wasSpool, let spool = candidate.activeSpool {
            if spool.hasLegacyTsp && !spool.tspExhausted {
                panes[paneID]?.cancelLegacyTsp(snapshotID: spool.snapshotID)
            }
            spool.closeFile()
            candidate.activeSpool = nil
        }
        candidate.bootstrapQueue.removeAll { $0 == paneID }
        candidate.pendingPanes.remove(paneID)
        candidate.capturingPanes.remove(paneID)
        candidate.bootstrapEvents.removeValue(forKey: paneID)
        candidate.bootstrapEventBytes.removeValue(forKey: paneID)
        if let state = candidate.lazyTspStates.removeValue(forKey: paneID) {
            state.stale?.cancelTimer()
            state.bumpEpoch()
        }
        return wasPendingSnap || wasSpool
    }

    func withControlDrainDeferred<T>(_ body: () -> T) -> T {
        let previous = deferControlDrain
        deferControlDrain = true
        let result = body()
        deferControlDrain = previous
        if !deferControlDrain {
            drainPendingControlWork()
        }
        return result
    }

    @discardableResult
    func retirePanes(_ ids: Set<MuxPaneID>, deferBootstrapAdvance: Bool = false) -> Set<ObjectIdentifier> {
        guard !ids.isEmpty else { return [] }
        return withControlDrainDeferred {
            var retiredClients = Set<ObjectIdentifier>()
            var notifications: [(Client, MuxPaneID, Int32?)] = []
            // Remove all retiring panes from authoritative maps first so any subscriber
            // backpressure disconnect triggered during notification never observes a split state.
            for id in ids {
                for (key, gui) in guiClients {
                    if retireBootstrap(for: id, from: gui) {
                        retiredClients.insert(key)
                    }
                    gui.focusedPanes.remove(id)
                    gui.visiblePanes.remove(id)
                    gui.desiredPaneSizes.removeValue(forKey: id)
                }
                paneFocusedState.removeValue(forKey: id)
                paneVisibleState.removeValue(forKey: id)
                panePtyOutputEnabled.removeValue(forKey: id)
                clipboardOwners = clipboardOwners.filter { $0.value.paneID != id }
                let exitStatus = panes[id]?.exitedStatus
                if let subscribers = paneSubscribers.removeValue(forKey: id) {
                    for subKey in subscribers {
                        guard let sub = controlClients[subKey] else { continue }
                        sub.subscribedPanes.remove(id)
                        if !sub.closed {
                            notifications.append((sub, id, exitStatus))
                        }
                    }
                }
                for ctrl in controlClients.values {
                    ctrl.ephemeralPanes.remove(id)
                }
                pendingEphemeralRetirements.remove(id)
                panes.removeValue(forKey: id)?.terminate()
            }
            for (sub, id, exitStatus) in notifications where !sub.closed {
                send(.controlPaneClosed(paneID: id, status: exitStatus), to: sub)
            }
            if !deferBootstrapAdvance {
                for key in retiredClients {
                    guard let gui = guiClients[key], !gui.closed else { continue }
                    startNextBootstrap(for: gui)
                    finishAttachIfReady(gui)
                }
            }
            return retiredClients
        }
    }

    private func selectClipboardClient(for paneID: MuxPaneID) -> Client? {
        let eligible = guiClients.values.filter {
            $0.attached && !$0.closed && ($0.supportsClipboard || !$0.supportsMultiClient)
        }
        guard !eligible.isEmpty else { return nil }
        if let focused = eligible.first(where: { $0.focusedPanes.contains(paneID) }) {
            return focused
        }
        if let visible = eligible.first(where: { $0.visiblePanes.contains(paneID) }) {
            return visible
        }
        // Solo legacy viewer may not report focus/visibility explicitly.
        if eligible.count == 1, !eligible[0].supportsMultiClient {
            return eligible[0]
        }
        return nil
    }

    func installCallbacks(for pane: MuxPaneHandle) {
        panes[pane.id] = pane
        _ = recomputePaneSize(for: pane.id, broadcast: false)
        pane.onDisplay = { [weak self] id, bytes in
            guard let self else { return }
            for gui in Array(self.guiClients.values) where gui.attached && !gui.closed {
                self.sendPaneDisplay(bytes, paneID: id, to: gui)
            }
        }
        pane.onPtyOutput = { [weak self] id, bytes in
            guard let self, !bytes.isEmpty, let subscribers = self.paneSubscribers[id] else { return }
            for subKey in subscribers {
                guard let sub = self.controlClients[subKey], !sub.closed else { continue }
                self.queueLiveEvent(.display(id, bytes), to: sub)
            }
        }
        pane.onPromptStart = { [weak self] id in
            guard let self, let subscribers = self.paneSubscribers[id] else { return }
            guard let frame = try? MuxFrameEncoder.control(.controlPromptStart(paneID: id)) else { return }
            for subKey in subscribers {
                guard let sub = self.controlClients[subKey], !sub.closed else { continue }
                self.queueLiveEvent(.control(frame), to: sub)
            }
        }
        pane.onNonEchoOutput = { [weak self] id, outputSeq in
            guard let self, let subscribers = self.paneSubscribers[id] else { return }
            guard let frame = try? MuxFrameEncoder.control(
                .controlOutput(paneID: id, outputSeq: outputSeq)
            ) else { return }
            for subKey in subscribers {
                guard let sub = self.controlClients[subKey], !sub.closed else { continue }
                self.queueLiveEvent(.control(frame), to: sub)
            }
        }
        pane.onTspApplied = { [weak self, weak pane] update, kind in
            guard let self, let pane else { return }
            for gui in Array(self.guiClients.values) where gui.attached && !gui.closed {
                if gui.supportsTspWindow {
                    self.sendLazyPaneTsp(update, kind: kind, pane: pane, to: gui)
                } else {
                    self.sendPaneTsp(update, to: gui)
                }
            }
            self.syncAggregatedVisibility(for: update.paneID)
        }
        pane.onNeedsResync = { [weak self] paneID in
            self?.restartBootstrapAfterContinuation(for: paneID)
        }
        pane.onMetadataChanged = { [weak self] paneID, metadata in
            guard let self else { return }
            for gui in Array(self.guiClients.values) where gui.attached && !gui.closed {
                self.sendPaneMessage(
                    .paneProcessMetadata(paneID: paneID, metadata: metadata),
                    paneID: paneID,
                    to: gui
                )
            }
        }
        pane.onInputRejected = { [weak self] _, originatorID, reason in
            guard let self, let client = self.clientsByOriginatorID[originatorID], !client.closed else { return }
            if reason == "backpressured" {
                self.send(.error(MuxErrorPayload(
                    code: "paneInputBackpressure",
                    message: "pane input queue is full; input was rejected"
                )), to: client)
            } else if client.role == .control {
                self.send(.error(MuxErrorPayload(
                    code: "paneClosed",
                    message: "pane closed before input was delivered"
                )), to: client)
            }
        }
        pane.onHolderReconnected = { [weak self, weak pane] paneID in
            guard let self, let pane, self.panes[paneID] === pane else { return }
            if !pane.published {
                pane.publish()
            }
            if let focused = self.paneFocusedState[paneID] {
                pane.setFocus(focused)
            }
            self.paneVisibleState.removeValue(forKey: paneID)
            self.syncAggregatedVisibility(for: paneID)
            self.panePtyOutputEnabled.removeValue(forKey: paneID)
            self.syncPtyOutputSubscription(for: paneID)
            _ = self.recomputePaneSize(for: paneID, broadcast: true)
            self.restartBootstrapAfterContinuation(for: paneID)
        }
        pane.onHolderDead = { [weak self, weak pane] paneID, status in
            guard let self, let pane, self.panes[paneID] === pane else { return }
            let keepOpenFlag: Bool? = pane.shouldRetainInViewerOnExit ? true : nil
            let exitMessage = MuxMessage.paneExit(paneID: paneID, status: status, keepOpen: keepOpenFlag)
            for gui in Array(self.guiClients.values) where gui.attached && !gui.closed {
                let wasPending = gui.pendingPanes.contains(paneID)
                    || gui.pendingSnapshot?.paneID == paneID
                    || gui.activeSpool?.paneID == paneID
                    || gui.bootstrapQueue.contains(paneID)
                if wasPending {
                    _ = self.retireBootstrap(for: paneID, from: gui)
                    self.send(exitMessage, to: gui)
                    self.startNextBootstrap(for: gui)
                    self.finishAttachIfReady(gui)
                } else {
                    self.sendPaneMessage(exitMessage, paneID: paneID, to: gui)
                }
            }
            if let subscribers = self.paneSubscribers[paneID],
               let frame = try? MuxFrameEncoder.control(exitMessage) {
                for subKey in subscribers {
                    guard let sub = self.controlClients[subKey], !sub.closed else { continue }
                    self.queueLiveEvent(.control(frame), to: sub)
                }
            }
        }
        pane.onClipboardRequest = { [weak self, weak pane] request, payloads in
            guard let self, let pane else { return }
            guard let target = self.selectClipboardClient(for: request.paneID) else {
                let requestID = request.id
                self.queue.async { [weak pane] in
                    pane?.completeClipboard(requestID: requestID, response: .init(
                        requestID: requestID, result: .denied, contents: [],
                        available: [], remember: false
                    ))
                }
                return
            }
            var outgoing = request
            if self.guiClients.count > 1, outgoing.kind == .read {
                outgoing.granted = false
                outgoing.canRemember = false
            }
            self.clipboardOwners[request.id] = (paneID: request.paneID, clientKey: ObjectIdentifier(target))
            self.send(.clipboardRequest(outgoing), to: target)
            for (index, payload) in payloads.enumerated() {
                var offset = 0
                repeat {
                    let end = min(payload.count, offset + MuxLimits.dataChunkBytes)
                    self.send(.clipboardChunk(.init(
                        requestID: request.id, contentIndex: index, offset: offset,
                        final: end == payload.count, data: payload.subdata(in: offset..<end)
                    )), to: target)
                    offset = end
                } while offset < payload.count
            }
        }
        pane.onNotification = { [weak self] paneID, title, body in
            guard let self else { return }
            for gui in Array(self.guiClients.values)
                where gui.attached && !gui.closed && !gui.pendingPanes.contains(paneID) {
                self.send(.desktopNotification(
                    paneID: paneID, title: title, body: body
                ), to: gui)
            }
        }
        pane.onExit = { [weak self, weak pane] id, status in
            guard let self else { return }
            let keepOpenFlag: Bool? = pane?.shouldRetainInViewerOnExit == true ? true : nil
            let exitMessage = MuxMessage.paneExit(paneID: id, status: status, keepOpen: keepOpenFlag)
            for gui in Array(self.guiClients.values) where gui.attached && !gui.closed {
                self.sendPaneMessage(exitMessage, paneID: id, to: gui)
            }
            if let subscribers = self.paneSubscribers[id],
               let frame = try? MuxFrameEncoder.control(exitMessage) {
                for subKey in subscribers {
                    guard let sub = self.controlClients[subKey], !sub.closed else { continue }
                    self.queueLiveEvent(.control(frame), to: sub)
                }
            }
        }
    }

    private func bufferPaneEvent(
        _ event: BufferedPaneEvent,
        paneID: MuxPaneID,
        byteCount: Int,
        client candidate: Client
    ) {
        let current = candidate.bootstrapEventBytes[paneID, default: 0]
        guard current <= MuxLimits.serverQueueBytes - min(MuxLimits.serverQueueBytes, byteCount) else {
            closeClient(candidate)
            return
        }
        candidate.bootstrapEvents[paneID, default: []].append(event)
        candidate.bootstrapEventBytes[paneID] = current + byteCount
    }

    private func sendPaneDisplay(_ bytes: Data, paneID: MuxPaneID, to candidate: Client) {
        guard !bytes.isEmpty else { return }
        if candidate.pendingPanes.contains(paneID) {
            guard candidate.capturingPanes.contains(paneID) else { return }
            bufferPaneEvent(.display(paneID, bytes), paneID: paneID, byteCount: bytes.count, client: candidate)
            return
        }
        sendPaneDisplayDirect(bytes, paneID: paneID, to: candidate)
    }

    private func sendPaneDisplayDirect(_ bytes: Data, paneID: MuxPaneID, to candidate: Client) {
        queueLiveEvent(.display(paneID, bytes), to: candidate)
    }

    private func sendPaneMessage(_ message: MuxMessage, paneID: MuxPaneID, to candidate: Client) {
        guard let frame = try? MuxFrameEncoder.control(message) else {
            closeClient(candidate)
            return
        }
        if candidate.pendingPanes.contains(paneID) {
            guard candidate.capturingPanes.contains(paneID) else { return }
            bufferPaneEvent(.control(frame), paneID: paneID, byteCount: frame.count, client: candidate)
            return
        }
        queueLiveEvent(.control(frame), to: candidate)
    }

    private func sendPaneTsp(_ update: MuxTspApplied, to candidate: Client) {
        let paneID = update.paneID
        if candidate.pendingPanes.contains(paneID) {
            guard candidate.capturingPanes.contains(paneID) else { return }
            bufferPaneEvent(
                .tsp(LiveTspUnit(paneID: paneID, updates: [update])),
                paneID: paneID, byteCount: update.payload.count, client: candidate
            )
            return
        }
        sendTspApplied(update, to: candidate)
    }

    private func flushBootstrapEvents(for paneID: MuxPaneID, to candidate: Client) {
        let events = candidate.bootstrapEvents.removeValue(forKey: paneID) ?? []
        candidate.bootstrapEventBytes.removeValue(forKey: paneID)
        for event in events where !candidate.closed {
            switch event {
            case .display(_, let bytes):
                sendPaneDisplayDirect(bytes, paneID: paneID, to: candidate)
            case .control(let frame):
                queueLiveEvent(.control(frame), to: candidate)
            case .tsp(let unit):
                if !candidate.supportsTspWindow { queueLiveEvent(.tsp(unit), to: candidate) }
            }
        }
        guard !candidate.closed, candidate.supportsTspWindow,
              panes[paneID]?.hasTspState == true else {
            syncAggregatedVisibility(for: paneID)
            return
        }
        let state = candidate.lazyTspState(for: paneID)
        state.stale?.cancelTimer()
        state.stale = nil
        state.bumpEpoch()
        state.activeTransfer = LazyTspTransfer(needsHeader: true, targetChildID: nil)
        syncAggregatedVisibility(for: paneID)
        drainLazyTransfers(for: candidate)
    }

    private func sendLazyPaneTsp(
        _ update: MuxTspApplied, kind: MuxHolderTspKind, pane: MuxPaneHandle, to candidate: Client
    ) {
        let paneID = update.paneID
        guard !candidate.pendingPanes.contains(paneID) else { return }
        let state = candidate.lazyTspState(for: paneID)
        if state.inFlightRPC {
            let bytes = update.payload.count
            guard state.pendingLiveBytes <= MuxLimits.serverQueueBytes - min(MuxLimits.serverQueueBytes, bytes) else {
                markLazyTspOverflow(paneID: paneID, for: candidate)
                syncAggregatedVisibility(for: paneID)
                drainLazyTransfers(for: candidate)
                return
            }
            state.pendingLiveUpdates.append((update, kind))
            state.pendingLiveBytes += bytes
            return
        }
        processLazyPaneTsp(update, kind: kind, pane: pane, state: state, to: candidate)
    }

    private func drainPendingLiveTsp(
        paneID: MuxPaneID, pane: MuxPaneHandle, state: LazyTspPaneState, to candidate: Client
    ) {
        while !state.inFlightRPC,
              !state.pendingLiveUpdates.isEmpty,
              !candidate.closed,
              candidate.lazyTspStates[paneID] === state {
            let (nextUpdate, nextKind) = state.pendingLiveUpdates.removeFirst()
            state.pendingLiveBytes = max(0, state.pendingLiveBytes - nextUpdate.payload.count)
            if nextUpdate.reset == true {
                // Preserve updates queued *after* this `.reset` (e.g. a subsequent `.open` and its
                // initial frames) so `bumpEpoch()` only discards stale pre-reset RPCs.
                let trailingAfterReset = state.pendingLiveUpdates
                state.pendingLiveUpdates.removeAll(keepingCapacity: false)
                state.pendingLiveBytes = 0
                processLazyPaneTsp(nextUpdate, kind: nextKind, pane: pane, state: state, to: candidate)
                for (postResetUpdate, postResetKind) in trailingAfterReset where !candidate.closed {
                    sendLazyPaneTsp(postResetUpdate, kind: postResetKind, pane: pane, to: candidate)
                }
                return
            }
            processLazyPaneTsp(nextUpdate, kind: nextKind, pane: pane, state: state, to: candidate)
        }
    }

    private func processLazyPaneTsp(
        _ update: MuxTspApplied,
        kind: MuxHolderTspKind,
        pane: MuxPaneHandle,
        state: LazyTspPaneState,
        to candidate: Client
    ) {
        let paneID = update.paneID
        if update.reset == true {
            state.stale?.cancelTimer()
            state.bumpEpoch()
            guard cancelLazyTspTransfer(paneID: paneID, state: state, for: candidate) else { return }
            candidate.lazyTspStates.removeValue(forKey: paneID)
            _ = sendLazyTspUnit(paneID: paneID, updates: [update], to: candidate)
            syncAggregatedVisibility(for: paneID)
            return
        }
        if case .blob(let blobID) = kind {
            guard state.stale == nil,
                  state.activeTransfer?.needsHeader != true,
                  !state.sentBlobIDs.contains(blobID) else {
                return
            }
            state.inFlightRPC = true
            let epoch = state.epoch
            pane.tspLazyBlobIfNeeded(
                blobID: blobID,
                loadedChatChildIDs: state.loadedChildIDs,
                sentBlobIDs: state.sentBlobIDs
            ) { [weak self, weak candidate, weak pane, weak state] result in
                guard let self, let candidate, let pane, let state,
                      !candidate.closed,
                      candidate.lazyTspStates[paneID] === state,
                      state.epoch == epoch else { return }
                state.inFlightRPC = false
                if case .success(let res) = result {
                    state.sentBlobIDs.formUnion(res.addedSentBlobIDs)
                    if !res.updates.isEmpty {
                        _ = self.sendLazyTspUnit(paneID: paneID, updates: res.updates, to: candidate)
                    }
                }
                self.drainPendingLiveTsp(paneID: paneID, pane: pane, state: state, to: candidate)
                self.drainLazyTransfers(for: candidate)
            }
            return
        }
        if case .open(chat: true) = kind {
            state.bumpEpoch()
            cancelLazyTspTransfer(paneID: paneID, state: state, for: candidate)
            debounceLazyTspReplay(paneID: paneID, state: state, for: candidate)
            syncAggregatedVisibility(for: paneID)
            return
        }
        if let stale = state.stale {
            if case .replay = stale { debounceLazyTspReplay(paneID: paneID, state: state, for: candidate) }
            return
        }
        // A scheduled header has not rebuilt the mirror yet. Its capture includes these updates.
        guard state.activeTransfer?.needsHeader != true else { return }

        if case .frame(let references, let moves, let targets, let additions) = kind {
            let matchesChat = state.matches(surfaceID: update.surfaceID, incarnation: update.incarnation)
            if matchesChat {
                func inWindow(_ childID: String?) -> Bool {
                    childID.map(state.loadedChildIDs.contains) ?? true
                }
                if moves.contains(where: { move in
                    let sourceLoaded = inWindow(move.sourceMainChildID)
                    return sourceLoaded != inWindow(move.destinationMainChildID) ||
                        (move.destinationParentID == "main" && move.sourceMainChildID != nil &&
                         sourceLoaded != inWindow(move.destinationBeforeID))
                }) {
                    markLazyTspOverflow(paneID: paneID, for: candidate)
                    syncAggregatedVisibility(for: paneID)
                    drainLazyTransfers(for: candidate)
                    return
                }
            }
            let needsTargets = matchesChat && !targets.isEmpty
            let needsRefs = !references.isEmpty
            if needsTargets || needsRefs {
                state.inFlightRPC = true
                let epoch = state.epoch
                resolveLazyFrameAsync(
                    update: update,
                    references: references,
                    targets: needsTargets ? targets : [],
                    additions: matchesChat ? additions : [],
                    pane: pane,
                    state: state,
                    epoch: epoch,
                    to: candidate
                )
                return
            }
            if matchesChat {
                func inWindow(_ childID: String?) -> Bool {
                    childID.map(state.loadedChildIDs.contains) ?? true
                }
                for addition in additions {
                    if inWindow(addition.beforeID) {
                        state.loadedChildIDs.insert(addition.id)
                    } else {
                        state.loadedChildIDs.remove(addition.id)
                    }
                }
            }
        } else if state.chatSurfaceID != nil {
            let chat = pane.tspChatSurfaceInfo
            if !state.matches(surfaceID: chat?.surfaceID, incarnation: chat?.incarnation) {
                guard cancelLazyTspTransfer(paneID: paneID, state: state, for: candidate) else { return }
                state.chatSurfaceID = nil
                state.chatIncarnation = nil
                state.loadedChildIDs.removeAll()
            }
        }
        if let removed = update.removedBlobIDs, !removed.isEmpty {
            state.sentBlobIDs.subtract(removed)
        }
        if sendLazyTspUnit(paneID: paneID, updates: [update], to: candidate) {
            state.lastLiveUpdateSequence = max(state.lastLiveUpdateSequence, update.updateSequence)
        }
    }

    private func resolveLazyFrameAsync(
        update: MuxTspApplied,
        references: [String],
        targets: [String],
        additions: [MuxHolderTspAddedChild],
        pane: MuxPaneHandle,
        state: LazyTspPaneState,
        epoch: UInt64,
        to candidate: Client
    ) {
        let paneID = pane.id
        let finishWithBlobs: (MuxTspWindow?) -> Void = { [weak self, weak candidate, weak pane, weak state] window in
            guard let self, let candidate, let pane, let state,
                  !candidate.closed,
                  candidate.lazyTspStates[paneID] === state,
                  state.epoch == epoch else { return }

            let deliverFrame: ([MuxTspApplied]) -> Void = { [weak self, weak candidate, weak pane, weak state] blobUpdates in
                guard let self, let candidate, let pane, let state,
                      !candidate.closed,
                      candidate.lazyTspStates[paneID] === state,
                      state.epoch == epoch else { return }
                state.inFlightRPC = false
                for addition in additions {
                    let beforeInWindow = addition.beforeID.map(state.loadedChildIDs.contains) ?? true
                    if beforeInWindow {
                        state.loadedChildIDs.insert(addition.id)
                    } else {
                        state.loadedChildIDs.remove(addition.id)
                    }
                }
                if let removed = update.removedBlobIDs, !removed.isEmpty {
                    state.sentBlobIDs.subtract(removed)
                }
                var allUpdates = blobUpdates
                allUpdates.append(update)
                if self.sendLazyTspUnit(paneID: paneID, updates: allUpdates, window: window, to: candidate) {
                    state.lastLiveUpdateSequence = max(state.lastLiveUpdateSequence, update.updateSequence)
                }
                self.drainPendingLiveTsp(paneID: paneID, pane: pane, state: state, to: candidate)
                self.drainLazyTransfers(for: candidate)
            }

            if references.isEmpty {
                deliverFrame([])
                return
            }
            pane.tspLazyBlobUpdates(
                blobIDs: Set(references),
                sentBlobIDs: state.sentBlobIDs
            ) { [weak candidate, weak state] result in
                guard let candidate, let state,
                      !candidate.closed,
                      candidate.lazyTspStates[paneID] === state,
                      state.epoch == epoch else { return }
                if case .success(let res) = result {
                    state.sentBlobIDs.formUnion(res.addedSentBlobIDs)
                    deliverFrame(res.updates)
                } else {
                    deliverFrame([])
                }
            }
        }

        guard !targets.isEmpty,
              let chat = pane.tspChatSurfaceInfo,
              state.matches(surfaceID: chat.surfaceID, incarnation: chat.incarnation) else {
            finishWithBlobs(nil)
            return
        }

        let childIDs = chat.mainChildIDs
        let windowStart = state.windowStart(in: childIDs)
        var allTargetChildren = Set<String>()
        var resolvedTargetChildren = Set<String>()
        var remainingTargets = targets.count

        let finishOrDeduplicate: (MuxTspWindow?) -> Void = { [weak self, weak candidate, weak state] window in
            guard let self, let candidate, let state,
                  !candidate.closed,
                  candidate.lazyTspStates[paneID] === state,
                  state.epoch == epoch else { return }
            if !allTargetChildren.isEmpty {
                let overlapsCapturedChild = allTargetChildren.contains { cid in
                    if let cap = state.childCapturedThroughSequence[cid] {
                        return update.updateSequence <= cap
                    }
                    return false
                }
                if overlapsCapturedChild {
                    // `navigationTargets` does not list every mutated node in a frame; trigger a clean
                    // resync rather than risking either duplicate application or dropped non-target edits.
                    state.inFlightRPC = false
                    self.markLazyTspOverflow(paneID: paneID, for: candidate)
                    self.syncAggregatedVisibility(for: paneID)
                    self.drainLazyTransfers(for: candidate)
                    return
                }
            }
            finishWithBlobs(window)
        }

        let afterTargetsResolved: () -> Void = { [weak self, weak candidate, weak state] in
            guard let self, let candidate, let state,
                  !candidate.closed,
                  candidate.lazyTspStates[paneID] === state,
                  state.epoch == epoch else { return }
            guard !resolvedTargetChildren.isEmpty,
                  let first = childIDs[..<windowStart].firstIndex(where: resolvedTargetChildren.contains) else {
                finishOrDeduplicate(nil)
                return
            }
            var indices = Array((first..<windowStart).reversed())
            func loadNextChild() {
                guard !candidate.closed,
                      candidate.lazyTspStates[paneID] === state,
                      state.epoch == epoch else { return }
                guard !indices.isEmpty else {
                    let window = state.activeTransfer == nil
                        ? state.window(paneID: paneID, olderCount: first)
                        : nil
                    finishOrDeduplicate(window)
                    return
                }
                let index = indices.removeFirst()
                let childID = childIDs[index]
                let beforeID = index + 1 < childIDs.count ? childIDs[index + 1] : nil
                pane.tspLazyRestoreMainChild(
                    surfaceID: chat.surfaceID,
                    incarnation: chat.incarnation,
                    childID: childID,
                    beforeID: beforeID,
                    sentBlobIDs: state.sentBlobIDs
                ) { [weak self, weak candidate, weak state] result in
                    guard let self, let candidate, let state,
                          !candidate.closed,
                          candidate.lazyTspStates[paneID] === state,
                          state.epoch == epoch else { return }
                    guard case .success(let child?) = result else {
                        state.inFlightRPC = false
                        self.markLazyTspOverflow(paneID: paneID, for: candidate)
                        self.syncAggregatedVisibility(for: paneID)
                        self.drainLazyTransfers(for: candidate)
                        return
                    }
                    state.sentBlobIDs.formUnion(child.addedSentBlobIDs)
                    state.loadedChildIDs.insert(childID)
                    if let capturedSeq = child.capturedThroughSequence {
                        state.childCapturedThroughSequence[childID] = max(
                            state.childCapturedThroughSequence[childID] ?? 0,
                            capturedSeq
                        )
                    }
                    guard self.sendLazyTspUnit(paneID: paneID, updates: child.updates, to: candidate) else {
                        state.inFlightRPC = false
                        return
                    }
                    loadNextChild()
                }
            }
            loadNextChild()
        }

        for target in targets {
            pane.tspTopLevelMainChildID(
                surfaceID: chat.surfaceID,
                incarnation: chat.incarnation,
                nodeID: target
            ) { [weak candidate, weak state] result in
                guard let candidate, let state,
                      !candidate.closed,
                      candidate.lazyTspStates[paneID] === state,
                      state.epoch == epoch else { return }
                if case .success(let childID?) = result {
                    allTargetChildren.insert(childID)
                    if !state.loadedChildIDs.contains(childID) {
                        resolvedTargetChildren.insert(childID)
                    }
                }
                remainingTargets -= 1
                if remainingTargets == 0 {
                    afterTargetsResolved()
                }
            }
        }
    }

    private func debounceLazyTspReplay(paneID: MuxPaneID, state: LazyTspPaneState, for candidate: Client) {
        guard !candidate.closed else { return }
        let now = DispatchTime.now()
        if case .replay(let cap, let timer) = state.stale {
            timer.schedule(deadline: min(now + .milliseconds(100), cap))
            return
        }
        let cap = now + .seconds(1)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self, weak candidate, weak state] in
            guard let self, let candidate, let state,
                  !candidate.closed, !candidate.pendingPanes.contains(paneID),
                  case .replay(let currentCap, _) = state.stale, cap == currentCap else { return }
            state.stale?.cancelTimer()
            state.stale = nil
            state.bumpEpoch()
            state.activeTransfer = LazyTspTransfer(needsHeader: true, targetChildID: nil)
            self.syncAggregatedVisibility(for: paneID)
            self.drainLazyTransfers(for: candidate)
        }
        state.stale = .replay(capDeadline: cap, timer: timer)
        timer.schedule(deadline: now + .milliseconds(100))
        timer.resume()
    }

    private func loadLazyTspHistory(_ request: MuxTspLoadHistory, for candidate: Client) {
        guard candidate.supportsTspWindow, !candidate.pendingPanes.contains(request.paneID),
              let pane = panes[request.paneID], let chat = pane.tspChatSurfaceInfo,
              let state = candidate.lazyTspStates[request.paneID], state.stale == nil,
              state.matches(surfaceID: request.surfaceID, incarnation: request.incarnation),
              chat.surfaceID == request.surfaceID, chat.incarnation == request.incarnation else { return }

        let applyTarget: (String?) -> Void = { [weak self, weak candidate, weak pane, weak state] requestedTarget in
            guard let self, let candidate, let pane, let state,
                  !candidate.closed,
                  candidate.lazyTspStates[request.paneID] === state,
                  state.stale == nil,
                  let currentChat = pane.tspChatSurfaceInfo,
                  state.matches(surfaceID: currentChat.surfaceID, incarnation: currentChat.incarnation) else { return }
            let windowStart = state.windowStart(in: currentChat.mainChildIDs)
            let olderIDs = currentChat.mainChildIDs.prefix(windowStart)
            var resolvedTarget: String?
            if let requestedTarget {
                if olderIDs.contains(requestedTarget) {
                    resolvedTarget = requestedTarget
                } else {
                    if state.activeTransfer == nil,
                       let window = state.window(paneID: pane.id, olderCount: windowStart) {
                        self.sendLazyTspWindow(window, to: candidate)
                    }
                    return
                }
            }
            var transfer = state.activeTransfer ?? LazyTspTransfer(needsHeader: false, targetChildID: nil)
            if let resolvedTarget {
                if let currentTarget = transfer.targetChildID {
                    transfer.targetChildID = olderIDs.first { $0 == currentTarget || $0 == resolvedTarget }
                } else {
                    transfer.targetChildID = resolvedTarget
                }
            }
            state.activeTransfer = transfer
            self.drainLazyTransfers(for: candidate)
        }

        if let through = request.throughNodeID {
            let epoch = state.epoch
            pane.tspTopLevelMainChildID(
                surfaceID: chat.surfaceID,
                incarnation: chat.incarnation,
                nodeID: through
            ) { [weak state] result in
                guard let state, state.epoch == epoch else { return }
                let resolved: String
                if case .success(let childID?) = result {
                    resolved = childID
                } else {
                    resolved = through
                }
                applyTarget(resolved)
            }
        } else {
            applyTarget(nil)
        }
    }

    private func searchLazyTspHistory(_ request: MuxTspSearch, for candidate: Client) {
        guard candidate.supportsTspWindow, !candidate.pendingPanes.contains(request.paneID),
              let pane = panes[request.paneID], let chat = pane.tspChatSurfaceInfo,
              let state = candidate.lazyTspStates[request.paneID], state.stale == nil,
              state.matches(surfaceID: request.surfaceID, incarnation: request.incarnation),
              chat.surfaceID == request.surfaceID, chat.incarnation == request.incarnation else { return }

        let windowStart = state.windowStart(in: chat.mainChildIDs)
        let unloadedIDs = Array(chat.mainChildIDs.prefix(windowStart))
        pane.tspSearchUnloaded(
            surfaceID: request.surfaceID,
            incarnation: request.incarnation,
            childIDs: unloadedIDs,
            query: request.query
        ) { [weak self, weak candidate] result in
            guard let self, let candidate, !candidate.closed else { return }
            if case .success(let res) = result {
                self.send(.tspSearchResult(MuxTspSearchResult(
                    paneID: request.paneID,
                    requestID: request.requestID,
                    total: res.total,
                    hits: res.hits
                )), to: candidate)
            }
        }
    }

    private func drainLazyTransfers(for candidate: Client) {
        guard candidate.supportsTspWindow, !candidate.closed, !candidate.closeAfterFlush,
              candidate.outbound.isEmpty, candidate.liveEvents.isEmpty else { return }
        var next: (MuxPaneHandle, LazyTspPaneState)?
        for (id, state) in candidate.lazyTspStates where !candidate.pendingPanes.contains(id) {
            guard !state.inFlightRPC, let pane = panes[id] else { continue }
            if case .overflow = state.stale {
                state.activeTransfer = LazyTspTransfer(needsHeader: true, targetChildID: nil)
            }
            guard state.cancelledWindow != nil || state.activeTransfer != nil else { continue }
            if next == nil { next = (pane, state) }
            if candidate.visiblePanes.contains(id) {
                next = (pane, state)
                break
            }
        }
        guard let (pane, state) = next else { return }
        let paneID = pane.id
        if let window = state.cancelledWindow {
            state.cancelledWindow = nil
            sendLazyTspWindow(window, to: candidate)
            return
        }
        guard let transfer = state.activeTransfer else { return }
        if transfer.needsHeader {
            state.inFlightRPC = true
            let epoch = state.epoch
            pane.tspLazyRestoreHeader(sentBlobIDs: state.sentBlobIDs) { [weak self, weak candidate, weak pane, weak state] result in
                guard let self, let candidate, let pane, let state,
                      !candidate.closed,
                      candidate.lazyTspStates[paneID] === state,
                      state.epoch == epoch else { return }
                state.inFlightRPC = false
                guard case .success(var header) = result else { return }
                state.sentBlobIDs.formUnion(header.addedSentBlobIDs)
                state.chatSurfaceID = header.chatSurfaceID
                state.chatIncarnation = header.chatIncarnation
                state.loadedChildIDs.removeAll()
                state.childCapturedThroughSequence.removeAll()
                state.stale = nil
                if let capturedSeq = header.capturedThroughSequence {
                    state.dropPendingLiveUpdates(through: capturedSeq)
                }
                var updatedTransfer = state.activeTransfer ?? transfer
                updatedTransfer.needsHeader = false
                let hasChildren = pane.tspChatSurfaceInfo?.mainChildIDs.isEmpty == false
                state.activeTransfer = hasChildren ? updatedTransfer : nil
                if header.chatSurfaceID == nil, !header.updates.isEmpty {
                    header.updates[0].lazyHeader = nil
                }
                self.sendLazyTspUnit(
                    paneID: paneID,
                    updates: header.updates,
                    window: hasChildren ? nil : state.window(paneID: paneID, olderCount: 0),
                    to: candidate
                )
                self.syncAggregatedVisibility(for: paneID)
                self.drainPendingLiveTsp(paneID: paneID, pane: pane, state: state, to: candidate)
                self.drainLazyTransfers(for: candidate)
            }
            return
        }
        guard let chat = pane.tspChatSurfaceInfo,
              state.matches(surfaceID: chat.surfaceID, incarnation: chat.incarnation) else {
            if let window = state.cancelTransfer(paneID: paneID) { sendLazyTspWindow(window, to: candidate) }
            return
        }
        let childIDs = chat.mainChildIDs
        let windowStart = state.windowStart(in: childIDs)
        guard windowStart > 0 else {
            if let window = state.cancelTransfer(paneID: paneID) { sendLazyTspWindow(window, to: candidate) }
            return
        }
        let childIndex = windowStart - 1
        let childID = childIDs[childIndex]
        let beforeID = childIndex + 1 < childIDs.count ? childIDs[childIndex + 1] : nil
        state.inFlightRPC = true
        let epoch = state.epoch
        pane.tspLazyRestoreMainChild(
            surfaceID: chat.surfaceID,
            incarnation: chat.incarnation,
            childID: childID,
            beforeID: beforeID,
            sentBlobIDs: state.sentBlobIDs
        ) { [weak self, weak candidate, weak pane, weak state] result in
            guard let self, let candidate, let pane, let state,
                  !candidate.closed,
                  candidate.lazyTspStates[paneID] === state,
                  state.epoch == epoch else { return }
            state.inFlightRPC = false
            guard case .success(let child?) = result else {
                if let window = state.cancelTransfer(paneID: paneID) {
                    self.sendLazyTspWindow(window, to: candidate)
                }
                self.drainPendingLiveTsp(paneID: paneID, pane: pane, state: state, to: candidate)
                return
            }
            state.sentBlobIDs.formUnion(child.addedSentBlobIDs)
            state.loadedChildIDs.insert(childID)
            if let capturedSeq = child.capturedThroughSequence {
                state.childCapturedThroughSequence[childID] = max(
                    state.childCapturedThroughSequence[childID] ?? 0,
                    capturedSeq
                )
            }
            var updatedTransfer = state.activeTransfer ?? transfer
            updatedTransfer.bytesSent += child.encodedBytes
            updatedTransfer.childrenSent += 1
            let currentChildIDs = pane.tspChatSurfaceInfo?.mainChildIDs ?? childIDs
            let olderCount = state.windowStart(in: currentChildIDs)
            let finished = olderCount == 0 || (updatedTransfer.targetChildID.map {
                !currentChildIDs.prefix(olderCount).contains($0)
            } ?? (updatedTransfer.childrenSent >= 1 && updatedTransfer.bytesSent >= updatedTransfer.softBudgetBytes))
            state.activeTransfer = finished ? nil : updatedTransfer
            self.sendLazyTspUnit(
                paneID: paneID,
                updates: child.updates,
                window: finished ? state.window(paneID: paneID, olderCount: olderCount) : nil,
                to: candidate
            )
            self.drainPendingLiveTsp(paneID: paneID, pane: pane, state: state, to: candidate)
            self.drainLazyTransfers(for: candidate)
        }
    }

    @discardableResult
    private func cancelLazyTspTransfer(paneID: MuxPaneID, state: LazyTspPaneState, for candidate: Client) -> Bool {
        guard let window = state.cancelTransfer(paneID: paneID) ?? state.cancelledWindow else { return true }
        state.cancelledWindow = nil
        guard sendLazyTspWindow(window, to: candidate) else {
            state.cancelledWindow = window
            return false
        }
        return true
    }

    private func markLazyTspOverflow(paneID: MuxPaneID, for candidate: Client) {
        let state = candidate.lazyTspState(for: paneID)
        state.stale?.cancelTimer()
        state.bumpEpoch()
        if let window = state.cancelTransfer(paneID: paneID) {
            state.cancelledWindow = window
        }
        state.stale = .overflow
    }

    func manifestFitsProtocolFrame(_ candidateManifest: MuxWorkspaceManifest) -> Bool {
        guard let encoded = try? MuxFrameEncoder.control(
            .attachManifest(candidateManifest, revision: manifestRevision &+ 1)
        ) else {
            return false
        }
        // Leave 512 KiB headroom for pane summaries in controlListResult and other wrapper fields.
        return encoded.count <= MuxLimits.frameBytes - 512 * 1024
    }

    private func manifestMayExceedFrameHeadroom(_ candidateManifest: MuxWorkspaceManifest) -> Bool {
        var estimatedBytes = candidateManifest.windows.count * 256
        for window in candidateManifest.windows {
            for tab in window.tabs {
                // JSON can expand a single ASCII control byte to 6 bytes (`\u00XX`).
                estimatedBytes += 256 + (tab.customTitle?.utf8.count ?? 0) * 6
                estimatedBytes += tab.root.paneIDs.count * 128
            }
        }
        return estimatedBytes > (MuxLimits.frameBytes - 512 * 1024) / 2
    }

    func validLayout(_ next: MuxWorkspaceManifest) -> Bool {
        guard (try? MuxManifestValidator.validate(next)) == Set(panes.keys) else { return false }
        if manifestMayExceedFrameHeadroom(next) {
            return manifestFitsProtocolFrame(next)
        }
        return true
    }

    private func rebalanceRetainedState() {
        guard !panes.isEmpty else { return }
        let usage = panes.mapValues { $0.retainedMemoryBytes }
        var total = usage.values.reduce(0, +)
        guard total > MuxLimits.retainedBytes else { return }
        let target = max(0, MuxLimits.retainedBytes / panes.count)
        for (id, current) in usage.sorted(by: { $0.value > $1.value }) where total > MuxLimits.retainedBytes {
            guard let pane = panes[id], current > target else { continue }
            let excess = total - MuxLimits.retainedBytes
            let reclaim = min(excess, current - target)
            pane.reclaimRetainedState(toward: current - reclaim)
            total -= reclaim
        }
    }

    private func pollMetadata() {
        let attachedClients = guiClients.values.filter { $0.attached && !$0.closed }
        guard !attachedClients.isEmpty else { return }
        for pane in panes.values {
            pane.refreshProcessMetadata()
        }
    }

    func send(_ message: MuxMessage, to candidate: Client) {
        guard let frame = try? MuxFrameEncoder.control(message) else {
            closeClient(candidate)
            return
        }
        queueLiveEvent(.control(frame), to: candidate)
    }

    private func sendThenClose(
        _ message: MuxMessage,
        to candidate: Client,
        discardQueued: Bool = false
    ) {
        candidate.closeAfterFlush = true
        if discardQueued {
            // Once any prefix of a frame is on the wire, its suffix cannot be
            // replaced by a different frame without corrupting the stream.
            guard !candidate.outboundFrameIsPartial else {
                closeClient(candidate)
                return
            }
            candidate.discardQueuedState()
        }
        let key = ObjectIdentifier(candidate)
        closingClients[key] = candidate
        candidate.closeTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        candidate.closeTimer = timer
        timer.schedule(deadline: .now() + 1)
        timer.setEventHandler { [weak self, weak candidate] in
            guard let self, let candidate else { return }
            self.closeClient(candidate)
        }
        timer.resume()
        do {
            enqueue(try MuxFrameEncoder.control(message), to: candidate)
            guard !candidate.closed else { return }
            candidate.readSource?.cancel()
            candidate.readSource = nil
            writeReady(candidate)
        } catch {
            closeClient(candidate)
        }
    }

    private func sendTspApplied(_ update: MuxTspApplied, to candidate: Client) {
        queueLiveEvent(.tsp(LiveTspUnit(paneID: update.paneID, updates: [update])), to: candidate)
    }

    @discardableResult
    private func sendLazyTspWindow(_ window: MuxTspWindow, to candidate: Client) -> Bool {
        sendLazyTspUnit(paneID: window.paneID, updates: [], window: window, to: candidate)
    }

    @discardableResult
    private func sendLazyTspUnit(
        paneID: MuxPaneID, updates: [MuxTspApplied], window: MuxTspWindow? = nil, to candidate: Client
    ) -> Bool {
        let windowFrame: Data?
        if let window {
            guard let frame = try? MuxFrameEncoder.control(.tspWindow(window)) else {
                closeClient(candidate)
                return false
            }
            windowFrame = frame
        } else {
            guard !updates.isEmpty else { return true }
            windowFrame = nil
        }
        return enqueueLiveEvent(
            .tsp(LiveTspUnit(paneID: paneID, updates: updates, windowFrame: windowFrame)), to: candidate
        )
    }

    func queueLiveEvent(_ event: BufferedPaneEvent, to candidate: Client) {
        _ = enqueueLiveEvent(event, to: candidate)
    }

    @discardableResult
    func enqueueLiveEvent(_ event: BufferedPaneEvent, to candidate: Client) -> Bool {
        guard !candidate.closed else { return false }
        let bytes = liveEventBytes(event)
        // The active transfer is bounded by retained-state limits and streamed
        // through the socket queue a chunk at a time. Waiting live deltas and
        // already-encoded socket bytes share the 8 MiB transport budget.
        guard candidate.liveBudget.enqueue(
            bytes: bytes,
            occupiedBytes: candidate.outbound.count
        ) else {
            if candidate.supportsTspWindow, case .tsp(let unit) = event {
                recoverLazyTspOverflow(triggeredBy: unit.paneID, for: candidate)
            } else {
                closeClient(candidate)
            }
            return false
        }
        candidate.liveEvents.append(event)
        pumpLiveEvents(for: candidate)
        return !candidate.closed
    }

    private func recoverLazyTspOverflow(triggeredBy paneID: MuxPaneID, for candidate: Client) {
        var affected = Set([paneID])
        // Keep the current atomic unit if framing has started, including its pending chunk.
        let keepFirst = candidate.pendingLiveFrame != nil || candidate.liveEventOffset != 0 ||
            candidate.liveTspUpdateIndex != 0
        let oldHeaderRemaining = candidate.activeSpool?.headerEventsRemaining ?? 0
        var retained = 0
        var retainedHeader = 0
        for index in candidate.liveEvents.indices {
            let event = candidate.liveEvents[index]
            if case .tsp(let unit) = event, index != 0 || !keepFirst {
                affected.insert(unit.paneID)
            } else {
                if retained != index { candidate.liveEvents[retained] = event }
                retained += 1
                if index < oldHeaderRemaining { retainedHeader += 1 }
            }
        }
        candidate.liveEvents.removeLast(candidate.liveEvents.count - retained)
        candidate.activeSpool?.headerEventsRemaining = retainedHeader
        candidate.liveBudget.rebuild(bytesList: candidate.liveEvents.map(liveEventBytes))
        for id in affected where panes[id] != nil { markLazyTspOverflow(paneID: id, for: candidate) }
        if candidate.outbound.isEmpty, candidate.liveEvents.isEmpty {
            queue.async { [weak self, weak candidate] in
                guard let self, let candidate else { return }
                drainLazyTransfers(for: candidate)
            }
        }
    }

    private func liveEventBytes(_ event: BufferedPaneEvent) -> Int {
        switch event {
        case .display(_, let payload): return payload.count
        case .tsp(let unit):
            return unit.updates.reduce(unit.windowFrame?.count ?? 0) { $0 + $1.payload.count }
        case .control(let frame): return frame.count
        }
    }

    private func pumpLiveEvents(for candidate: Client) {
        while let event = candidate.liveEvents.first, !candidate.closed {
            let frame: Data
            let consumed: Int
            let complete: Bool
            if let pending = candidate.pendingLiveFrame {
                frame = pending
                consumed = candidate.pendingLiveConsumed
                complete = candidate.pendingLiveComplete
            } else {
                do {
                    switch event {
                    case .display(let paneID, let payload):
                        let end = min(payload.count, candidate.liveEventOffset + MuxLimits.dataChunkBytes)
                        frame = try MuxFrameEncoder.paneBytes(
                            tag: .paneDisplayLive,
                            paneID: paneID,
                            bytes: payload.subdata(in: candidate.liveEventOffset..<end)
                        )
                        consumed = end - candidate.liveEventOffset
                        complete = end == payload.count
                    case .tsp(let unit):
                        if candidate.liveTspUpdateIndex == unit.updates.count, let windowFrame = unit.windowFrame {
                            frame = windowFrame
                            consumed = 0
                            complete = true
                            break
                        }
                        let update = unit.updates[candidate.liveTspUpdateIndex]
                        let end = min(
                            update.payload.count,
                            candidate.liveEventOffset + MuxLimits.dataChunkBytes / 2
                        )
                        frame = try MuxFrameEncoder.control(.tspApplied(.init(
                            paneID: update.paneID,
                            surfaceID: update.surfaceID,
                            incarnation: update.incarnation,
                            producerSequence: update.producerSequence,
                            updateSequence: update.updateSequence,
                            offset: candidate.liveEventOffset,
                            final: end == update.payload.count,
                            transient: update.transient,
                            payload: update.payload.subdata(in: candidate.liveEventOffset..<end),
                            reset: update.reset,
                            removedBlobIDs: update.removedBlobIDs,
                            lazyHeader: update.lazyHeader
                        )))
                        consumed = end - candidate.liveEventOffset
                        complete = end == update.payload.count
                    case .control(let encoded):
                        frame = encoded
                        consumed = 0
                        complete = true
                    }
                } catch {
                    closeClient(candidate)
                    return
                }
                candidate.pendingLiveFrame = frame
                candidate.pendingLiveConsumed = consumed
                candidate.pendingLiveComplete = complete
            }
            guard frame.count <= MuxLimits.serverQueueBytes - candidate.outbound.count else { return }
            enqueue(frame, to: candidate)
            candidate.pendingLiveFrame = nil
            candidate.pendingLiveConsumed = 0
            candidate.pendingLiveComplete = false
            if complete {
                candidate.liveEventOffset = 0
                if case .tsp(let unit) = event, candidate.liveTspUpdateIndex < unit.updates.count {
                    candidate.liveTspUpdateIndex += 1
                    if candidate.liveTspUpdateIndex < unit.updates.count || unit.windowFrame != nil { continue }
                }
                candidate.liveEvents.removeFirst()
                candidate.liveTspUpdateIndex = 0
                candidate.liveBudget.completeActive()
                if let spool = candidate.activeSpool, spool.headerEventsRemaining > 0 {
                    spool.headerEventsRemaining -= 1
                    if spool.headerEventsRemaining == 0 {
                        drainCheckpoint(for: candidate)
                        if candidate.closed { return }
                    }
                }
            } else {
                candidate.liveEventOffset += consumed
            }
        }
    }

    private func enqueue(_ data: Data, to candidate: Client) {
        guard candidate.outbound.count <= MuxLimits.serverQueueBytes - min(MuxLimits.serverQueueBytes, data.count) else {
            closeClient(candidate); return
        }
        candidate.outbound.append(data)
        candidate.outboundFrameLengths.append(data.count)
        if candidate.writeSource == nil {
            let source = DispatchSource.makeWriteSource(fileDescriptor: candidate.fd, queue: queue)
            candidate.writeSource = source
            source.setEventHandler { [weak self, weak candidate] in
                guard let self, let candidate else { return }
                writeReady(candidate)
            }
            source.resume()
        }
    }

    private func writeReady(_ candidate: Client) {
        if candidate.outbound.isEmpty {
            if let spool = candidate.activeSpool, !spool.trailerSent, spool.headerEventsRemaining == 0 {
                drainCheckpoint(for: candidate)
            }
            pumpLiveEvents(for: candidate)
            if candidate.outbound.isEmpty, candidate.liveEvents.isEmpty {
                drainCheckpoint(for: candidate)
                drainLazyTransfers(for: candidate)
                drainFileDownloads(for: candidate)
            }
        }
        guard !candidate.outbound.isEmpty else {
            candidate.writeSource?.cancel(); candidate.writeSource = nil
            return
        }
        let count = candidate.outbound.withUnsafeBytes {
            muxSocketSend(candidate.fd, $0.baseAddress, $0.count)
        }
        if count > 0 {
            candidate.outbound.removeFirst(count)
            var consumed = count
            while consumed > 0, let frameLength = candidate.outboundFrameLengths.first {
                if consumed < frameLength {
                    candidate.outboundFrameLengths[0] = frameLength - consumed
                    candidate.outboundFrameIsPartial = true
                    consumed = 0
                } else {
                    consumed -= frameLength
                    candidate.outboundFrameLengths.removeFirst()
                    candidate.outboundFrameIsPartial = false
                }
            }
            if let spool = candidate.activeSpool, !spool.trailerSent, spool.headerEventsRemaining == 0 {
                drainCheckpoint(for: candidate)
            }
            pumpLiveEvents(for: candidate)
            if candidate.outbound.isEmpty, candidate.liveEvents.isEmpty {
                drainCheckpoint(for: candidate)
                drainLazyTransfers(for: candidate)
                drainFileDownloads(for: candidate)
            }
        } else if count < 0, errno != EAGAIN, errno != EWOULDBLOCK, errno != EINTR {
            closeClient(candidate)
            return
        }
        if candidate.outbound.isEmpty, candidate.closeAfterFlush {
            closeClient(candidate)
        } else if candidate.outbound.isEmpty, candidate.activeSpool?.trailerSent != false {
            candidate.writeSource?.cancel(); candidate.writeSource = nil
        }
    }

    func closeClient(_ candidate: Client?) {
        guard let candidate, !candidate.closed else { return }
        candidate.closed = true
        clientsByOriginatorID.removeValue(forKey: candidate.inputOriginatorID)
        candidate.discardLazyTspStates()
        candidate.discardFileTransfers()
        if let pending = candidate.pendingSnapshot {
            if !candidate.supportsTspWindow {
                panes[pending.paneID]?.cancelLegacyTsp(snapshotID: pending.snapshotID)
            }
            candidate.pendingSnapshot = nil
        }
        handshakingClients.removeValue(forKey: candidate.fd)
        candidate.handshakeTimer?.cancel(); candidate.handshakeTimer = nil
        candidate.closeTimer?.cancel(); candidate.closeTimer = nil
        closingClients.removeValue(forKey: ObjectIdentifier(candidate))
        candidate.readSource?.cancel(); candidate.readSource = nil
        candidate.writeSource?.cancel(); candidate.writeSource = nil
        if let spool = candidate.activeSpool {
            if spool.hasLegacyTsp && !spool.tspExhausted {
                panes[spool.paneID]?.cancelLegacyTsp(snapshotID: spool.snapshotID)
            }
            spool.closeFile()
            candidate.activeSpool = nil
        }
        if candidate.fd >= 0 {
            close(candidate.fd)
            candidate.fd = -1
        }
        if candidate.role == .gui {
            let key = ObjectIdentifier(candidate)
            guiClients.removeValue(forKey: key)
            let ownedClipboard = clipboardOwners.filter { $0.value.clientKey == key }
            for (requestID, owner) in ownedClipboard {
                clipboardOwners.removeValue(forKey: requestID)
                panes[owner.paneID]?.completeClipboard(requestID: requestID, response: .init(
                    requestID: requestID, result: .denied, contents: [],
                    available: [], remember: false
                ))
            }
            let affectedFocus = candidate.focusedPanes
            let affectedVisibility = candidate.visiblePanes
            candidate.focusedPanes.removeAll()
            candidate.visiblePanes.removeAll()
            candidate.desiredPaneSizes.removeAll()
            for paneID in affectedFocus {
                syncAggregatedFocus(for: paneID)
            }
            for paneID in affectedVisibility {
                syncAggregatedVisibility(for: paneID)
                _ = recomputePaneSize(for: paneID, broadcast: true)
            }
            if guiClients.isEmpty {
                panes.values.forEach {
                    $0.denyClipboardRequests()
                    $0.setFocus(false)
                    $0.setVisibility(false)
                }
                paneFocusedState.removeAll()
                paneVisibleState.removeAll()
            }
            scheduleIdleExitIfNeeded()
        } else if candidate.role == .control {
            let key = ObjectIdentifier(candidate)
            controlClients.removeValue(forKey: key)
            for paneID in candidate.subscribedPanes {
                paneSubscribers[paneID]?.remove(key)
                if paneSubscribers[paneID]?.isEmpty == true {
                    paneSubscribers.removeValue(forKey: paneID)
                }
                syncPtyOutputSubscription(for: paneID)
            }
            candidate.subscribedPanes.removeAll()
            pendingControlMutations.removeAll { $0.owner == key }
            if !candidate.ephemeralPanes.isEmpty {
                pendingEphemeralRetirements.formUnion(candidate.ephemeralPanes)
                candidate.ephemeralPanes.removeAll()
            }
            drainPendingControlWork()
            scheduleIdleExitIfNeeded()
        }
    }

    func scheduleIdleExitIfNeeded() {
        idleTimer?.cancel(); idleTimer = nil
        guard !shuttingDown, hasAttached, guiClients.isEmpty, controlClients.isEmpty, panes.isEmpty else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5)
        timer.setEventHandler { [weak self] in
            guard let self, self.guiClients.isEmpty, self.controlClients.isEmpty, self.panes.isEmpty else { return }
            self.stop()
        }
        timer.resume(); idleTimer = timer
    }

    private func configureDescriptor(_ fd: Int32, nonblocking: Bool) throws {
        let descriptorFlags = fcntl(fd, F_GETFD)
        guard descriptorFlags >= 0, fcntl(fd, F_SETFD, descriptorFlags | FD_CLOEXEC) == 0 else {
            throw ServerError.socket(errno)
        }
        if nonblocking {
            let statusFlags = fcntl(fd, F_GETFL)
            guard statusFlags >= 0, fcntl(fd, F_SETFL, statusFlags | O_NONBLOCK) == 0 else {
                throw ServerError.socket(errno)
            }
        }
    }
    private func socketAddress(_ path: String) throws -> (address: sockaddr_un, length: socklen_t) {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw MuxProtocolError.invalidEndpoint("Unix socket path is too long")
        }

        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: bytes.count) { destination in
                for (index, byte) in bytes.enumerated() { destination[index] = byte }
            }
        }
        let pathOffset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path) ?? MemoryLayout<sa_family_t>.size
        let length = socklen_t(pathOffset + bytes.count)
        return (address, length)
    }
}
