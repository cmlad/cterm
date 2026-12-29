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
        let metadata: MuxProcessMetadata
        let exitStatus: Int32?
        var tspUpdates: AnyIterator<MuxTspApplied>
        var tspExhausted = false
        var trailerSent = false
        var readBuffer = [UInt8](repeating: 0, count: MuxLimits.dataChunkBytes)
        init(
            fd: Int32,
            paneID: MuxPaneID,
            generation: UInt64,
            metadata: MuxProcessMetadata,
            exitStatus: Int32?,
            tspUpdates: AnyIterator<MuxTspApplied>
        ) {
            self.fd = fd
            self.paneID = paneID
            self.generation = generation
            self.metadata = metadata
            self.exitStatus = exitStatus
            self.tspUpdates = tspUpdates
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
        var activeSpool: CheckpointSpool?
        var subscribedPanes = Set<MuxPaneID>()
        var ephemeralPanes = Set<MuxPaneID>()
        var focusedPanes = Set<MuxPaneID>()
        var visiblePanes = Set<MuxPaneID>()
        var desiredPaneSizes: [MuxPaneID: MuxPaneSize] = [:]
        var lazyTspStates: [MuxPaneID: LazyTspPaneState] = [:]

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

        init(fd: Int32) { self.fd = fd }
        deinit {
            if fd >= 0 { close(fd) }
        }
    }

    private let endpoint: MuxEndpoint
    private let autoStarted: Bool
    private let programVersion: String
    private let queue = DispatchQueue(label: "com.cmlad.cterm.mux.server")
    private let instance = UUID()
    private var lockFD: Int32 = -1
    private var listenerFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    var guiClients: [ObjectIdentifier: Client] = [:]
    private var activeLegacyToken: UUID?
    private var acceptedMultiClientTokens = Set<UUID>()
    var manifest = MuxWorkspaceManifest.empty
    var manifestRevision: UInt64 = 0
    var panes: [MuxPaneID: MuxPane] = [:]
    private var nextBootstrapGeneration: UInt64 = 0
    private var paneFocusedState: [MuxPaneID: Bool] = [:]
    private var paneVisibleState: [MuxPaneID: Bool] = [:]
    private var hasAttached = false
    private var startupTimer: DispatchSourceTimer?
    private var handshakingClients: [Int32: Client] = [:]
    var controlClients: [ObjectIdentifier: Client] = [:]
    var paneSubscribers: [MuxPaneID: Set<ObjectIdentifier>] = [:]
    var pendingControlMutations: [(owner: ObjectIdentifier, work: () -> Void)] = []
    var pendingEphemeralRetirements = Set<MuxPaneID>()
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

    init(endpoint: MuxEndpoint, autoStarted: Bool, programVersion: String) {
        self.endpoint = endpoint
        self.autoStarted = autoStarted
        self.programVersion = programVersion
    }

    func run() throws {
        try queue.sync { try openEndpoint() }
        installTimers()
        stopped.wait()
    }

    func stop(terminatePanes: Bool = false) {
        queue.async { [self] in
            if terminatePanes { panes.values.forEach { $0.terminate() } }
            for candidate in Array(guiClients.values) { closeClient(candidate) }
            for candidate in Array(controlClients.values) { closeClient(candidate) }
            for candidate in Array(handshakingClients.values) { closeClient(candidate) }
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
                guard let self, !hasAttached else { return }
                stop()
            }
            startup.resume(); startupTimer = startup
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
            let newClient = Client(fd: fd)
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
            switch panes[paneID]?.input(bytes, queued: queued) ?? .closed {
            case .accepted:
                return
            case .closed:
                if candidate.role == .control, !bytes.isEmpty {
                    send(.error(MuxErrorPayload(
                        code: "paneClosed",
                        message: "pane closed before input was delivered"
                    )), to: candidate)
                }
                return
            case .backpressured:
                send(.error(MuxErrorPayload(
                    code: "paneInputBackpressure",
                    message: "pane input queue is full; input was rejected"
                )), to: candidate)
                return
            }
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
            send(
                .serverHello(
                    major: MuxProtocolVersion.major,
                    instance: instance,
                    build: MuxProtocolVersion.daemonBuildTag,
                    capabilities: [
                        MuxCapability.control,
                        MuxCapability.workspaceSync,
                        MuxCapability.multiClient,
                        MuxCapability.clipboard,
                        MuxCapability.queuedInput,
                        MuxCapability.tspWindow,
                    ]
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
            if !candidate.supportsMultiClient,
               guiClients.count == 1,
               (baseRevision == nil || baseRevision == manifestRevision),
               validLayout(finalManifest) {
                manifest = finalManifest
            }
            if let token = candidate.token {
                acceptedMultiClientTokens.remove(token)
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
        let anyVisible = guiClients.values.contains { $0.attached && !$0.closed && $0.visiblePanes.contains(paneID) }
        if paneVisibleState[paneID] != anyVisible {
            paneVisibleState[paneID] = anyVisible
            pane.setVisibility(anyVisible)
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

    private func pruneOrphanedQuickOmpWindows() {
        let quickWindowPaneIDs = Set(
            manifest.windows
                .filter { $0.isQuickOmp == true }
                .flatMap(\.tabs)
                .flatMap { $0.root.paneIDs }
        )
        guard !quickWindowPaneIDs.isEmpty else { return }
        manifest = manifest.removing(paneIDs: quickWindowPaneIDs)
        manifestRevision &+= 1
        _ = retirePanes(quickWindowPaneIDs)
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
                for previous in Array(guiClients.values) where previous !== candidate {
                    closeClient(previous)
                }
            } else {
                activeLegacyToken = token
                acceptedMultiClientTokens.removeAll()
                for previous in Array(guiClients.values) where previous !== candidate {
                    sendThenClose(.displaced, to: previous, discardQueued: true)
                }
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
            activeLegacyToken = nil
            acceptedMultiClientTokens.insert(token)
            for previous in Array(guiClients.values) where previous !== candidate {
                sendThenClose(.displaced, to: previous, discardQueued: true)
            }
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
                for existing in Array(guiClients.values) where existing.token == token && existing !== candidate {
                    closeClient(existing)
                }
            } else {
                activeLegacyToken = nil
                acceptedMultiClientTokens.insert(token)
                for existing in Array(guiClients.values) where existing.token == token && existing !== candidate {
                    closeClient(existing)
                }
                if guiClients.isEmpty {
                    pruneOrphanedQuickOmpWindows()
                }
            }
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
              candidate.activeSpool == nil else { return }
        candidate.attachReadySent = true
        send(.attachReady, to: candidate)
    }

    func startNextBootstrap(for candidate: Client) {
        guard candidate.activeSpool == nil, !candidate.bootstrapQueue.isEmpty else { return }
        let id = candidate.bootstrapQueue.removeFirst()
        guard let pane = panes[id] else {
            candidate.pendingPanes.remove(id)
            startNextBootstrap(for: candidate)
            return
        }
        pane.refreshProcessMetadata()
        nextBootstrapGeneration &+= 1
        let generation = nextBootstrapGeneration
        send(.paneBootstrapBegin(paneID: id, generation: generation), to: candidate)
        send(.paneReset(paneID: id, generation: generation), to: candidate)
        send(.paneBootstrapGrid(paneID: id, generation: generation, size: pane.size), to: candidate)
        do {
            candidate.capturingPanes.insert(id)
            candidate.activeSpool = CheckpointSpool(
                fd: try pane.checkpointSpool(),
                paneID: id,
                generation: generation,
                metadata: pane.metadata,
                exitStatus: pane.exitedStatus,
                tspUpdates: candidate.supportsTspWindow ? AnyIterator { nil } : pane.tspRestoreUpdateIterator()
            )
            drainCheckpoint(for: candidate)
        } catch {
            send(.error(MuxErrorPayload(code: "bootstrap", message: error.localizedDescription)), to: candidate)
            closeClient(candidate)
        }
    }

    private func drainCheckpoint(for candidate: Client) {
        guard let spool = candidate.activeSpool,
              let pane = panes[spool.paneID],
              candidate.liveEvents.isEmpty else { return }
        if spool.fd >= 0 {
            while candidate.outbound.count + MuxLimits.dataChunkBytes + 64 <= MuxLimits.serverQueueBytes {
                let count = read(spool.fd, &spool.readBuffer, spool.readBuffer.count)
                if count > 0 {
                    do {
                        enqueue(try MuxFrameEncoder.paneBytes(
                            tag: .paneCheckpoint, paneID: spool.paneID,
                            generation: spool.generation,
                            bytes: Data(spool.readBuffer.prefix(count))
                        ), to: candidate)
                    } catch { closeClient(candidate) }
                    continue
                }
                if count < 0, errno == EINTR { continue }
                if count < 0 { closeClient(candidate); return }
                spool.closeFile()
                break
            }
        }
        guard spool.fd < 0, !spool.trailerSent else { return }
        if !spool.tspExhausted {
            guard candidate.liveEvents.isEmpty else { return }
            if let update = spool.tspUpdates.next() {
                sendTspApplied(update, to: candidate)
                return
            }
            spool.tspExhausted = true
        }
        spool.trailerSent = true
        send(.paneProcessSnapshot(paneID: pane.id, metadata: spool.metadata), to: candidate)
        if let status = spool.exitStatus {
            send(.paneExit(paneID: pane.id, status: status, keepOpen: pane.shouldRetainInViewerOnExit ? true : nil), to: candidate)
        }
        send(.paneBootstrapEnd(paneID: pane.id, generation: spool.generation), to: candidate)
    }


    private func restartBootstrapAfterContinuation(for paneID: MuxPaneID) {
        guard panes[paneID] != nil else { return }
        for gui in Array(guiClients.values) where gui.attached && !gui.closed {
            if gui.activeSpool?.paneID == paneID {
                gui.activeSpool?.closeFile()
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
            }
            gui.capturingPanes.remove(paneID)
            gui.bootstrapEvents.removeValue(forKey: paneID)
            gui.bootstrapEventBytes.removeValue(forKey: paneID)
            startNextBootstrap(for: gui)
        }
    }

    func runWorkspaceTransaction(
        commit: MuxStructuralCommit,
        originatingClient: Client? = nil,
        capturePrePublish: Bool = false,
        retainAfterExit: Bool = false,
        completion: @escaping @Sendable (Result<[MuxPane], Error>) -> Void
    ) {
        let muxSocketPath = endpoint.isDefault ? nil : endpoint.path
        let transaction = MuxWorkspaceTransaction(
            queue: queue,
            oldManifest: manifest,
            existingPaneIDs: Set(panes.keys),
            commit: commit,
            launch: { [weak self, weak originatingClient] launch, launchCompletion in
                guard let self else { return }
                var launch = launch
                if let size = originatingClient?.desiredPaneSizes[launch.paneID]
                    ?? self.guiClients.values.compactMap({ $0.desiredPaneSizes[launch.paneID] }).first {
                    launch.initialSize = size
                }
                let inherited = launch.workingDirectory == nil
                    ? launch.inheritWorkingDirectoryFrom.flatMap { self.panes[$0]?.metadata.workingDirectory }
                    : nil
                MuxPane.stage(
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
            },
            completion: { [weak self] result in
                guard let self else { return }
                self.withControlDrainDeferred {
                    switch result {
                    case .failure(let error):
                        completion(.failure(error))
                    case .success(let staged):
                        let stagedPanes = staged.compactMap { $0.value as? MuxPane }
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
                for pane in stagedPanes {
                    self.installCallbacks(for: pane)
                }
                self.manifest = commit.manifest
                self.manifestRevision &+= 1
                let retiredClients = self.retirePanes(Set(commit.destroy), deferBootstrapAdvance: true)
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
                    self.startNextBootstrap(for: gui)
                    if retiredClients.contains(ObjectIdentifier(gui)) {
                        self.finishAttachIfReady(gui)
                    }
                }
                for pane in stagedPanes {
                    pane.publish()
                }
                self.scheduleIdleExitIfNeeded()
            }
        }
    }

    @discardableResult
    private func retireBootstrap(for paneID: MuxPaneID, from candidate: Client) -> Bool {
        let wasActive = candidate.activeSpool?.paneID == paneID
        if wasActive {
            candidate.activeSpool?.closeFile()
            candidate.activeSpool = nil
        }
        candidate.bootstrapQueue.removeAll { $0 == paneID }
        candidate.pendingPanes.remove(paneID)
        candidate.capturingPanes.remove(paneID)
        candidate.bootstrapEvents.removeValue(forKey: paneID)
        candidate.bootstrapEventBytes.removeValue(forKey: paneID)
        candidate.lazyTspStates.removeValue(forKey: paneID)?.stale?.cancelTimer()
        return wasActive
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

    func installCallbacks(for pane: MuxPane) {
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
        pane.onTspAppliedWithDelivery = { [weak self, weak pane] update, kind in
            guard let self, let pane else { return false }
            var deliveredToVisible = false
            for gui in Array(self.guiClients.values) where gui.attached && !gui.closed {
                let accepted: Bool
                if gui.supportsTspWindow {
                    accepted = self.sendLazyPaneTsp(update, kind: kind, pane: pane, to: gui)
                } else {
                    self.sendPaneTsp(update, to: gui)
                    accepted = true
                }
                if accepted && gui.visiblePanes.contains(update.paneID) {
                    deliveredToVisible = true
                }
            }
            return deliveredToVisible
        }
        pane.onRetainedCapacityRequest = { [weak self, weak pane] bytes, protection in
            guard let self, let pane else { return false }
            return self.rebalanceRetainedState(
                reserving: bytes, for: pane.id, protection: protection
            )
        }
        pane.onNeedsResync = { [weak self] paneID in
            self?.restartBootstrapAfterContinuation(for: paneID)
        }
        pane.onClipboardRequest = { [weak self, weak pane] request, payloads in
            guard let self, let pane else { return }
            guard let target = self.selectClipboardClient(for: request.paneID) else {
                // Completion can release libghostty-vt deferred state. Never
                // do that from inside the parser callback that created it.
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
                // In multi-viewer mode, an OSC 52 read cannot be reliably attributed
                // to the selected device; always require fresh approval on it.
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
              panes[paneID]?.hasTspState == true else { return }
        let state = candidate.lazyTspState(for: paneID)
        state.stale?.cancelTimer()
        state.stale = nil
        state.activeTransfer = LazyTspTransfer(needsHeader: true, targetChildID: nil)
        drainLazyTransfers(for: candidate)
    }

    private func sendLazyPaneTsp(
        _ update: MuxTspApplied, kind: TspAppliedKind, pane: MuxPane, to candidate: Client
    ) -> Bool {
        let paneID = update.paneID
        guard !candidate.pendingPanes.contains(paneID) else { return false }
        let state = candidate.lazyTspState(for: paneID)
        if update.reset == true {
            state.stale?.cancelTimer()
            guard cancelLazyTspTransfer(paneID: paneID, state: state, for: candidate) else { return false }
            candidate.lazyTspStates.removeValue(forKey: paneID)
            return sendLazyTspUnit(paneID: paneID, updates: [update], to: candidate)
        }
        if case .blob(let blobID) = kind {
            guard state.stale == nil,
                  state.activeTransfer?.needsHeader != true,
                  !state.sentBlobIDs.contains(blobID),
                  pane.tspClientNeedsBlob(blobID, loadedChatChildIDs: state.loadedChildIDs) else {
                return false
            }
            let blobUpdates = pane.tspLazyBlobUpdates(for: [blobID], sentBlobIDs: &state.sentBlobIDs)
            guard !blobUpdates.isEmpty else { return false }
            return sendLazyTspUnit(paneID: paneID, updates: blobUpdates, to: candidate)
        }
        if case .open(chat: true) = kind {
            cancelLazyTspTransfer(paneID: paneID, state: state, for: candidate)
            debounceLazyTspReplay(paneID: paneID, state: state, for: candidate)
            return false
        }
        if let stale = state.stale {
            if case .replay = stale { debounceLazyTspReplay(paneID: paneID, state: state, for: candidate) }
            return false
        }
        // A scheduled header has not rebuilt the mirror yet. Its capture includes these updates.
        guard state.activeTransfer?.needsHeader != true else { return false }

        var updates: [MuxTspApplied] = []
        var window: MuxTspWindow?
        if case .frame(let references, let moves, let targets, let additions) = kind {
            if state.matches(surfaceID: update.surfaceID, incarnation: update.incarnation) {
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
                    drainLazyTransfers(for: candidate)
                    return false
                }
                if !targets.isEmpty {
                    let navigation = loadLazyTspNavigationTargets(targets, pane: pane, state: state, to: candidate)
                    guard navigation.accepted else { return false }
                    window = navigation.window
                }
                for addition in additions {
                    if inWindow(addition.beforeID) {
                        state.loadedChildIDs.insert(addition.id)
                    } else {
                        state.loadedChildIDs.remove(addition.id)
                    }
                }
            }
            if !references.isEmpty {
                updates = pane.tspLazyBlobUpdates(for: references, sentBlobIDs: &state.sentBlobIDs)
            }
        } else if state.chatSurfaceID != nil {
            let chat = pane.tspChatSurfaceInfo
            if !state.matches(surfaceID: chat?.surfaceID, incarnation: chat?.incarnation) {
                guard cancelLazyTspTransfer(paneID: paneID, state: state, for: candidate) else { return false }
                state.chatSurfaceID = nil
                state.chatIncarnation = nil
                state.loadedChildIDs.removeAll()
            }
        }
        if let removed = update.removedBlobIDs, !removed.isEmpty {
            state.sentBlobIDs.subtract(removed)
        }
        updates.append(update)
        guard sendLazyTspUnit(paneID: paneID, updates: updates, window: window, to: candidate) else {
            return false
        }
        state.lastLiveUpdateSequence = max(state.lastLiveUpdateSequence, update.updateSequence)
        return true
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
            state.activeTransfer = LazyTspTransfer(needsHeader: true, targetChildID: nil)
            drainLazyTransfers(for: candidate)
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

        let windowStart = state.windowStart(in: chat.mainChildIDs)
        let olderIDs = chat.mainChildIDs.prefix(windowStart)
        var requestedTarget: String?
        if let through = request.throughNodeID {
            let childID = pane.tspTopLevelMainChildID(
                surfaceID: chat.surfaceID, incarnation: chat.incarnation, nodeID: through
            ) ?? through
            if olderIDs.contains(childID) {
                requestedTarget = childID
            } else {
                if state.activeTransfer == nil,
                   let window = state.window(paneID: pane.id, olderCount: windowStart) {
                    sendLazyTspWindow(window, to: candidate)
                }
                return
            }
        }
        var transfer = state.activeTransfer ?? LazyTspTransfer(needsHeader: false, targetChildID: nil)
        if let requestedTarget {
            if let currentTarget = transfer.targetChildID {
                transfer.targetChildID = olderIDs.first { $0 == currentTarget || $0 == requestedTarget }
            } else {
                transfer.targetChildID = requestedTarget
            }
        }
        state.activeTransfer = transfer
        drainLazyTransfers(for: candidate)
    }

    private func searchLazyTspHistory(_ request: MuxTspSearch, for candidate: Client) {
        guard candidate.supportsTspWindow, !candidate.pendingPanes.contains(request.paneID),
              let pane = panes[request.paneID], let chat = pane.tspChatSurfaceInfo,
              let state = candidate.lazyTspStates[request.paneID], state.stale == nil,
              state.matches(surfaceID: request.surfaceID, incarnation: request.incarnation),
              chat.surfaceID == request.surfaceID, chat.incarnation == request.incarnation else { return }

        let windowStart = state.windowStart(in: chat.mainChildIDs)
        let result = pane.tspSearchUnloaded(
            surfaceID: request.surfaceID, incarnation: request.incarnation,
            childIDs: Array(chat.mainChildIDs.prefix(windowStart)), query: request.query
        )
        send(.tspSearchResult(MuxTspSearchResult(
            paneID: request.paneID, requestID: request.requestID, total: result.total, hits: result.hits
        )), to: candidate)
    }

    private func loadLazyTspNavigationTargets(
        _ targets: [String], pane: MuxPane, state: LazyTspPaneState, to candidate: Client
    ) -> (accepted: Bool, window: MuxTspWindow?) {
        guard let chat = pane.tspChatSurfaceInfo,
              state.matches(surfaceID: chat.surfaceID, incarnation: chat.incarnation) else { return (true, nil) }
        let childIDs = chat.mainChildIDs
        let windowStart = state.windowStart(in: childIDs)
        var targetChildren = Set<String>()
        for target in targets {
            if let childID = pane.tspTopLevelMainChildID(
                surfaceID: chat.surfaceID, incarnation: chat.incarnation, nodeID: target
            ), !state.loadedChildIDs.contains(childID) {
                targetChildren.insert(childID)
            }
        }
        guard !targetChildren.isEmpty,
              let first = childIDs[..<windowStart].firstIndex(where: targetChildren.contains) else { return (true, nil) }
        for index in (first..<windowStart).reversed() {
            guard let child = captureLazyTspChild(at: index, in: childIDs, pane: pane, state: state),
                  sendLazyTspUnit(paneID: pane.id, updates: child.updates, to: candidate) else { return (false, nil) }
        }
        // An already-running transfer reports the resulting window when it finishes.
        return (true, state.activeTransfer == nil ? state.window(paneID: pane.id, olderCount: first) : nil)
    }

    private func captureLazyTspChild(
        at index: Int, in childIDs: [String], pane: MuxPane, state: LazyTspPaneState
    ) -> (updates: [MuxTspApplied], encodedBytes: Int)? {
        guard let surfaceID = state.chatSurfaceID, let incarnation = state.chatIncarnation else { return nil }
        let childID = childIDs[index]
        let child = pane.tspLazyRestoreMainChild(
            surfaceID: surfaceID, incarnation: incarnation, childID: childID,
            beforeID: index + 1 < childIDs.count ? childIDs[index + 1] : nil,
            sentBlobIDs: &state.sentBlobIDs
        )
        if child != nil { state.loadedChildIDs.insert(childID) }
        return child
    }

    private func drainLazyTransfers(for candidate: Client) {
        guard candidate.supportsTspWindow, !candidate.closed, !candidate.closeAfterFlush,
              candidate.outbound.isEmpty, candidate.liveEvents.isEmpty else { return }
        var next: (MuxPane, LazyTspPaneState)?
        for (id, state) in candidate.lazyTspStates where !candidate.pendingPanes.contains(id) {
            guard let pane = panes[id] else { continue }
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
        guard var transfer = state.activeTransfer else { return }
        if transfer.needsHeader {
            var header = pane.tspLazyRestoreHeader(sentBlobIDs: &state.sentBlobIDs)
            state.chatSurfaceID = header.chatSurfaceID
            state.chatIncarnation = header.chatIncarnation
            state.loadedChildIDs.removeAll()
            state.stale = nil
            transfer.needsHeader = false
            let hasChildren = pane.tspChatSurfaceInfo?.mainChildIDs.isEmpty == false
            state.activeTransfer = hasChildren ? transfer : nil
            if header.chatSurfaceID == nil {
                // No chat surface means no closing window notification to release drawing.
                header.updates[0].lazyHeader = nil
            }
            sendLazyTspUnit(
                paneID: paneID, updates: header.updates,
                window: hasChildren ? nil : state.window(paneID: paneID, olderCount: 0), to: candidate
            )
            return
        }
        guard let chat = pane.tspChatSurfaceInfo,
              state.matches(surfaceID: chat.surfaceID, incarnation: chat.incarnation) else {
            if let window = state.cancelTransfer(paneID: paneID) { sendLazyTspWindow(window, to: candidate) }
            return
        }
        let childIDs = chat.mainChildIDs
        let windowStart = state.windowStart(in: childIDs)
        guard windowStart > 0,
              let child = captureLazyTspChild(at: windowStart - 1, in: childIDs, pane: pane, state: state) else {
            if let window = state.cancelTransfer(paneID: paneID) { sendLazyTspWindow(window, to: candidate) }
            return
        }
        transfer.bytesSent += child.encodedBytes
        transfer.childrenSent += 1
        let olderCount = windowStart - 1
        let finished = olderCount == 0 || (transfer.targetChildID.map {
            !childIDs.prefix(olderCount).contains($0)
        } ?? (transfer.childrenSent >= 1 && transfer.bytesSent >= transfer.softBudgetBytes))
        state.activeTransfer = finished ? nil : transfer
        sendLazyTspUnit(
            paneID: paneID, updates: child.updates,
            window: finished ? state.window(paneID: paneID, olderCount: olderCount) : nil, to: candidate
        )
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

    @discardableResult
    private func rebalanceRetainedState(
        reserving reservedGrowth: Int = 0,
        for protectedPaneID: MuxPaneID? = nil,
        protection: TspReclaimProtection = TspReclaimProtection()
    ) -> Bool {
        guard !panes.isEmpty else { return reservedGrowth <= MuxLimits.retainedBytes }
        var usage = panes.mapValues { $0.retainedMemoryUsage() }
        var total = usage.values.reduce(0, +)
        guard total + reservedGrowth > MuxLimits.retainedBytes else { return true }
        let target = max(0, (MuxLimits.retainedBytes - reservedGrowth) / panes.count)
        while total + reservedGrowth > MuxLimits.retainedBytes {
            var freedThisPass = 0
            for (id, current) in usage.sorted(by: { $0.value > $1.value })
                where total + reservedGrowth > MuxLimits.retainedBytes {
                guard let pane = panes[id], current > target else { continue }
                let excess = total + reservedGrowth - MuxLimits.retainedBytes
                let reclaim = min(excess, current - target)
                let freed = pane.reclaimRetainedState(
                    toward: current - reclaim,
                    protection: id == protectedPaneID ? protection : TspReclaimProtection()
                )
                freedThisPass += freed
                total -= freed
                usage[id] = pane.retainedMemoryUsage()
            }
            if freedThisPass == 0 { break }
        }
        // Equalization is a preference, not a floor. If protected state keeps
        // one pane above its share, reclaim eligible history from every other
        // pane before rejecting otherwise-valid growth.
        while total + reservedGrowth > MuxLimits.retainedBytes {
            var freedThisPass = 0
            for (id, current) in usage.sorted(by: { $0.value > $1.value })
                where total + reservedGrowth > MuxLimits.retainedBytes {
                guard let pane = panes[id] else { continue }
                let excess = total + reservedGrowth - MuxLimits.retainedBytes
                let freed = pane.reclaimRetainedState(
                    toward: max(0, current - excess),
                    protection: id == protectedPaneID ? protection : TspReclaimProtection()
                )
                freedThisPass += freed
                total -= freed
                usage[id] = pane.retainedMemoryUsage()
            }
            if freedThisPass == 0 { break }
        }
        return total + reservedGrowth <= MuxLimits.retainedBytes
    }

    private func pollMetadata() {
        let attachedClients = guiClients.values.filter { $0.attached && !$0.closed }
        guard !attachedClients.isEmpty else { return }
        for pane in panes.values {
            let old = pane.metadata
            pane.refreshProcessMetadata()
            if pane.metadata != old {
                for gui in attachedClients where !gui.closed {
                    sendPaneMessage(
                        .paneProcessMetadata(paneID: pane.id, metadata: pane.metadata),
                        paneID: pane.id,
                        to: gui
                    )
                }
            }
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
    private func enqueueLiveEvent(_ event: BufferedPaneEvent, to candidate: Client) -> Bool {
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
        var retained = 0
        for index in candidate.liveEvents.indices {
            let event = candidate.liveEvents[index]
            if case .tsp(let unit) = event, index != 0 || !keepFirst {
                affected.insert(unit.paneID)
            } else {
                if retained != index { candidate.liveEvents[retained] = event }
                retained += 1
            }
        }
        candidate.liveEvents.removeLast(candidate.liveEvents.count - retained)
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
            pumpLiveEvents(for: candidate)
            if candidate.outbound.isEmpty, candidate.liveEvents.isEmpty {
                drainCheckpoint(for: candidate)
                drainLazyTransfers(for: candidate)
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
            pumpLiveEvents(for: candidate)
            if candidate.outbound.isEmpty, candidate.liveEvents.isEmpty {
                drainCheckpoint(for: candidate)
                drainLazyTransfers(for: candidate)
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
        candidate.discardLazyTspStates()
        handshakingClients.removeValue(forKey: candidate.fd)
        candidate.handshakeTimer?.cancel(); candidate.handshakeTimer = nil
        candidate.closeTimer?.cancel(); candidate.closeTimer = nil
        closingClients.removeValue(forKey: ObjectIdentifier(candidate))
        candidate.readSource?.cancel(); candidate.readSource = nil
        candidate.writeSource?.cancel(); candidate.writeSource = nil
        candidate.activeSpool?.closeFile()
        candidate.activeSpool = nil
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
        guard hasAttached, guiClients.isEmpty, controlClients.isEmpty, panes.isEmpty else { return }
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
