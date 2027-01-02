import Darwin
import Foundation
#if os(macOS)
import ServiceManagement
#endif

@MainActor
protocol MuxClientDelegate: AnyObject {
    func muxClient(_ client: MuxClient, attached manifest: MuxWorkspaceManifest)
    func muxClientReady(_ client: MuxClient)
    func muxClient(_ client: MuxClient, received message: MuxMessage) -> Bool
    func muxClient(_ client: MuxClient, paneID: MuxPaneID, generation: UInt64, checkpoint: Data) -> Bool
    func muxClient(_ client: MuxClient, paneID: MuxPaneID, liveDisplay: Data) -> Bool

    func muxClient(_ client: MuxClient, failed error: Error)
    func muxClientWasDisplaced(_ client: MuxClient)
    func muxClientTransportClosed(_ client: MuxClient)
}

@MainActor
final class MuxClient {
    enum State: Equatable {
        case disconnected
        case connecting
        case bootstrapping
        case attached(UUID)
        case displaced
        case failed(String)
    }

    enum Transport: Equatable, Sendable {
        case unixSocket(MuxEndpoint)
        case ssh(host: String)
        case peer(MuxPeerHost)
    }

    struct PeerDialResult {
        let socketFD: Int32
        let cancel: () -> Void
        let takeError: () -> (denied: Bool, message: String)?
    }

    weak var delegate: MuxClientDelegate?
    var onConnectionStatus: ((String) -> Void)?
    var peerDialer: ((MuxPeerHost) throws -> PeerDialResult)?
    #if os(macOS)
    var onRouteChange: (() -> Void)?
    /// `nil` while disconnected, for local sockets, and for a peer connection before `cterm-net`
    /// reports its path.
    private(set) var route: ServerRoute? {
        didSet { if route != oldValue { onRouteChange?() } }
    }
    #endif
    private(set) var state: State = .disconnected
    private(set) var manifest = MuxWorkspaceManifest.empty
    private(set) var manifestRevision: UInt64 = 0
    private(set) var transport: Transport
    var endpoint: MuxEndpoint {
        switch transport {
        case .unixSocket(let ep): ep
        case .ssh(let host): MuxEndpoint(socketPath: "ssh://\(host)", isDefault: false)
        case .peer(let host): MuxEndpoint(socketPath: "peer://\(host.id)", isDefault: false)
        }
    }
    var isDefaultLocal: Bool {
        if case .unixSocket(let ep) = transport { return ep.isDefault }
        return false
    }
    var isLocalUnixSocket: Bool {
        if case .unixSocket = transport { return true }
        return false
    }
    var sshHost: String? {
        if case .ssh(let host) = transport { return host }
        return nil
    }
    var peerHost: MuxPeerHost? {
        if case .peer(let host) = transport { return host }
        return nil
    }
    private var instance: UUID?
    private var hasCompletedAttachForInstance = false
    /// Build tag of the daemon actually serving this client; `nil` for daemons that predate reporting it.
    private(set) var serverBuild: String?
    #if os(macOS)
    /// Remote OS reported by the SSH probe (e.g. `"Linux"`, `"Darwin"`).
    private(set) var remoteSshOS: String?
    /// Installed `cterm-net` version reported by the SSH probe, if present.
    private(set) var remoteSshNetVersion: String?
    #endif
    private(set) var serverSupportsMultiClient = false
    private var serverSupportsQueuedInput = false
    private(set) var serverSupportsTspWindow = false
    private(set) var serverSupportsOmpFork = false
    private(set) var replacedServerInstance = false
    private var token = UUID()
    private var fd: Int32 = -1
    private var decoder = MuxFrameDecoder()
    private var frameDelivery = MuxFrameDeliveryPump()
    private var framePumpScheduled = false
    private var readSourceSuspended = false
    private var transportGeneration: UInt64 = 0

    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var outbound = MuxWriteQueue()
    private var didStartDefault = false
    private var startupAttemptsRemaining = 0
    private let ioQueue = DispatchQueue.main
    private var reconnectDelayMilliseconds = 100
    private var flushCompletion: (() -> Void)?
    private var peerCancel: (() -> Void)?
    private var peerTakeError: (() -> (denied: Bool, message: String)?)?
    private var allowTakeoverOnNextAttach = false
    private var isBackgroundSuspended = false
    private var reconnectTask: Task<Void, Never>?
    #if os(macOS)
    private var detachedReapers: [pid_t: DispatchSourceProcess] = [:]
    private var sshConnectTask: Task<Void, Never>?
    private var sshProxyPID: pid_t = -1
    private var sshStderrFD: Int32 = -1
    private var sshStderrSource: DispatchSourceRead?
    private var sshStderrBuffer = Data()
    /// Stderr bytes after the last newline, held until their line is complete.
    private var sshStderrPartialLine = Data()
    private static let pathReportPrefix = Data("cterm-net: path ".utf8)
    #endif
    private var intentionallyDisconnected = false

    var canSendOperations: Bool {
        switch state {
        case .bootstrapping, .attached: true
        default: false
        }
    }

    init(endpoint: MuxEndpoint) {
        self.transport = .unixSocket(endpoint)
    }

    init(sshHost: String) {
        self.transport = .ssh(host: sshHost)
    }

    init(peer: MuxPeerHost) {
        self.transport = .peer(peer)
    }

    convenience init(arguments: [String] = CommandLine.arguments, environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        try self.init(endpoint: MuxEndpoint.resolve(arguments: arguments, environment: environment))
    }

    func connect(allowTakeover: Bool = true) {
        guard !intentionallyDisconnected, !isBackgroundSuspended else { return }
        switch state {
        case .connecting, .bootstrapping, .attached, .displaced:
            return
        case .disconnected, .failed:
            break
        }
        allowTakeoverOnNextAttach = allowTakeover
        state = .connecting
        switch transport {
        case .unixSocket(let ep):
            #if os(macOS)
            connectOnQueue(path: ep.path)
            #else
            fail(MuxProtocolError.invalidEndpoint("Unix socket transport is unavailable on this platform (\(ep.path))."))
            #endif
        case .ssh(let host):
            #if os(macOS)
            connectOverSsh(host: host)
            #else
            fail(MuxPeerError.dialFailed(host: host, detail: "SSH transport is unavailable on this platform."))
            #endif
        case .peer(let host):
            do {
                if let dialer = peerDialer {
                    let result = try dialer(host)
                    adoptConnectedSocket(
                        result.socketFD,
                        peerCancel: result.cancel,
                        peerTakeError: result.takeError
                    )
                } else {
                    #if os(macOS)
                    let connection = try MuxPeerTransport.connect(host)
                    adoptConnectedSocket(connection.socketFD, sshPID: connection.pid, sshStderrFD: connection.stderrFD)
                    #else
                    fail(MuxPeerError.dialFailed(host: host.name, detail: "Peer transport is not configured."))
                    #endif
                }
            } catch {
                #if os(iOS)
                if !Self.isPermanentPeerConnectError(error) {
                    onConnectionStatus?(error.localizedDescription)
                    schedulePeerReconnectAfterConnectFailure()
                    return
                }
                #endif
                fail(error)
            }
        }
    }

    #if os(iOS)
    private static func isPermanentPeerConnectError(_ error: Error) -> Bool {
        if let netError = error as? CtermNetError {
            switch netError {
            case .unreachable, .cancelled, .io:
                return false
            case .denied, .invalidCode:
                return true
            }
        }
        return true
    }

    private func schedulePeerReconnectAfterConnectFailure() {
        disconnectTransport()
        guard !intentionallyDisconnected, !isBackgroundSuspended, state != .displaced else { return }
        delegate?.muxClientTransportClosed(self)
        state = .disconnected
        let delay = reconnectDelayMilliseconds
        reconnectDelayMilliseconds = min(2_000, reconnectDelayMilliseconds * 2)
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delay))
            guard let self,
                  !Task.isCancelled,
                  !self.intentionallyDisconnected,
                  !self.isBackgroundSuspended,
                  self.state == .disconnected else { return }
            self.reconnectTask = nil
            self.connect(allowTakeover: self.instance == nil)
        }
    }
    #endif

    func retryConnect() {
        guard !intentionallyDisconnected, state != .displaced else { return }
        isBackgroundSuspended = false
        disconnectTransport()
        didStartDefault = false
        startupAttemptsRemaining = 0
        reconnectDelayMilliseconds = 100
        state = .disconnected
        connect(allowTakeover: true)
    }

    func reattach() {
        guard !intentionallyDisconnected, state == .displaced else { return }
        isBackgroundSuspended = false
        disconnectTransport()
        instance = nil
        hasCompletedAttachForInstance = false
        didStartDefault = false
        startupAttemptsRemaining = 0
        reconnectDelayMilliseconds = 100
        state = .disconnected
        connect(allowTakeover: true)
    }

    func disconnectForBackground() {
        guard !intentionallyDisconnected else { return }
        switch state {
        case .connecting, .bootstrapping, .attached:
            isBackgroundSuspended = true
            disconnectTransport()
            state = .disconnected
            delegate?.muxClientTransportClosed(self)
        case .disconnected:
            if reconnectTask != nil {
                isBackgroundSuspended = true
                reconnectTask?.cancel()
                reconnectTask = nil
            }
        case .displaced, .failed:
            break
        }
    }

    @discardableResult
    func resumeFromBackground() -> Bool {
        guard isBackgroundSuspended else { return false }
        isBackgroundSuspended = false
        guard !intentionallyDisconnected else { return true }
        switch state {
        case .displaced, .failed:
            return true
        case .disconnected, .connecting, .bootstrapping, .attached:
            reconnectDelayMilliseconds = 100
            connect(allowTakeover: instance == nil)
            return true
        }
    }

    /// Immediately retries or recycles the transport after a network path restoration or
    /// interface switch (e.g. offline → online or Wi-Fi ↔ Cellular). Never overrides
    /// `.displaced`, `.failed`, intentional disconnects, or background suspension.
    func reconnectNowIfNeeded(forceIfAttached: Bool = false) {
        guard !intentionallyDisconnected, !isBackgroundSuspended else { return }
        switch state {
        case .displaced, .failed:
            return
        case .disconnected:
            reconnectTask?.cancel()
            reconnectTask = nil
            reconnectDelayMilliseconds = 100
            #if os(iOS)
            connect(allowTakeover: instance == nil)
            #else
            connect(allowTakeover: true)
            #endif
        case .connecting:
            disconnectTransport()
            state = .disconnected
            reconnectDelayMilliseconds = 100
            #if os(iOS)
            connect(allowTakeover: instance == nil)
            #else
            connect(allowTakeover: true)
            #endif
        case .bootstrapping:
            disconnectTransport()
            if !hasCompletedAttachForInstance {
                instance = nil
            }
            state = .disconnected
            delegate?.muxClientTransportClosed(self)
            reconnectDelayMilliseconds = 100
            #if os(iOS)
            connect(allowTakeover: instance == nil)
            #else
            connect(allowTakeover: true)
            #endif
        case .attached:
            guard forceIfAttached else { return }
            disconnectTransport()
            state = .disconnected
            delegate?.muxClientTransportClosed(self)
            reconnectDelayMilliseconds = 100
            #if os(iOS)
            connect(allowTakeover: instance == nil)
            #else
            connect(allowTakeover: true)
            #endif
        }
    }

    func disconnectForRetry(reason: String) {
        isBackgroundSuspended = false
        disconnectTransport()
        state = .failed(reason)
    }

    #if os(macOS)
    /// Stops the default local coordinator serving this connection (preserving committed pane
    /// holders) and reconnects once it has exited, starting a fresh coordinator from the current
    /// app bundle.
    func restartLocalDaemon() async throws {
        guard isDefaultLocal, fd >= 0 else {
            throw NSError(domain: "cterm.mux", code: Int(ENOTCONN), userInfo: [
                NSLocalizedDescriptionKey: "Not connected to the local multiplexer.",
            ])
        }
        // The endpoint is a user-only socket, so its peer is our own daemon.
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid > 1 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        // Hold reconnects until the old daemon is gone: launchd will not start the agent
        // again while its previous process is still running.
        intentionallyDisconnected = true
        disconnectTransport()
        state = .disconnected
        delegate?.muxClientTransportClosed(self)
        defer {
            intentionallyDisconnected = false
            retryConnect()
        }
        guard kill(pid, SIGTERM) == 0 || errno == ESRCH else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        func exited(within seconds: Int) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(seconds)
            while kill(pid, 0) == 0 || errno != ESRCH {
                if ContinuousClock.now >= deadline { return false }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return true
        }
        if await exited(within: 3) { return }
        _ = kill(pid, SIGKILL)
        guard await exited(within: 2) else {
            throw NSError(domain: "cterm.mux", code: Int(ETIMEDOUT), userInfo: [
                NSLocalizedDescriptionKey: "The multiplexer (PID \(pid)) did not exit.",
            ])
        }
    }

    /// Upgrades (if outdated) and restarts the remote `cterm-mux` coordinator serving this
    /// connection (preserving committed pane holders) and reconnects so the window resumes on
    /// the new build.
    func restartRemoteDaemon() async throws {
        switch transport {
        case .ssh(let host):
            intentionallyDisconnected = true
            disconnectTransport()
            state = .disconnected
            delegate?.muxClientTransportClosed(self)
            defer {
                intentionallyDisconnected = false
                retryConnect()
            }
            try await MuxSshBootstrap.stopRemoteDaemon(host: host)
        case .peer(let host):
            intentionallyDisconnected = true
            disconnectTransport()
            state = .disconnected
            delegate?.muxClientTransportClosed(self)
            defer {
                intentionallyDisconnected = false
                retryConnect()
            }
            try await RemoteAccess.shared.upgradeAndRestartPeerMux(host)
        case .unixSocket:
            throw NSError(domain: "cterm.mux", code: Int(ENOTCONN), userInfo: [
                NSLocalizedDescriptionKey: "Not connected to a remote multiplexer.",
            ])
        }
    }

    /// Upgrades (if outdated) and restarts `cterm-net` on the remote Linux host serving this
    /// connection. For mesh connections, drops and reconnects once the remote daemon restarts
    /// so running terminals resume seamlessly.
    func restartRemoteNetServer() async throws {
        switch transport {
        case .peer(let host):
            try await RemoteAccess.shared.upgradeAndRestartPeerNet(host)
            guard !intentionallyDisconnected, state != .displaced else { return }
            intentionallyDisconnected = true
            disconnectTransport()
            state = .disconnected
            delegate?.muxClientTransportClosed(self)
            intentionallyDisconnected = false
            retryConnect()
        case .ssh(let host):
            try await RemoteAccess.shared.upgradeAndRestartSshNet(sshHost: host)
            if let bundled = RemoteAccess.shared.bundledNetVersion, !bundled.isEmpty {
                remoteSshNetVersion = bundled
            }
        case .unixSocket:
            throw NSError(domain: "cterm.mux", code: Int(ENOTCONN), userInfo: [
                NSLocalizedDescriptionKey: "Not connected to a remote multiplexer.",
            ])
        }
    }
    #endif

    func disconnectPermanently() {
        intentionallyDisconnected = true
        isBackgroundSuspended = false
        disconnectTransport()
        state = .disconnected
    }

    #if os(macOS)
    private func connectOverSsh(host: String) {
        sshConnectTask?.cancel()
        sshConnectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let connection = try await MuxSshBootstrap.prepareAndConnect(host: host) { [weak self] status in
                    Task { @MainActor [weak self] in
                        self?.onConnectionStatus?(status)
                    }
                }
                guard !Task.isCancelled, !self.intentionallyDisconnected else {
                    close(connection.socketFD)
                    if connection.stderrFD >= 0 { close(connection.stderrFD) }
                    if connection.pid > 0 { _ = kill(connection.pid, SIGTERM) }
                    return
                }
                self.remoteSshOS = connection.remoteOS
                self.remoteSshNetVersion = connection.remoteNetVersion
                self.adoptConnectedSocket(
                    connection.socketFD,
                    sshPID: connection.pid,
                    sshStderrFD: connection.stderrFD
                )
            } catch is CancellationError {
                return
            } catch {
                guard !self.intentionallyDisconnected else { return }
                self.fail(error)
            }
        }
    }

    private func connectOnQueue(path: String) {
        let socketFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard socketFD >= 0 else { reportConnectFailure(errno) ; return }
        guard configureDescriptor(socketFD) else { close(socketFD); reportConnectFailure(errno); return }
        var noSigPipe: Int32 = 1
        _ = setsockopt(socketFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout.size(ofValue: noSigPipe)))
        do {
            let socket = try socketAddress(path)
            let result = withUnsafePointer(to: socket.address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(socketFD, $0, socket.length)
                }
            }
            if result < 0, errno != EINPROGRESS {
                let error = errno
                close(socketFD)
                reportConnectFailure(error)
                return
            }
            Task { @MainActor [weak self] in self?.adoptConnectedSocket(socketFD) }
        } catch {
            close(socketFD)
            Task { @MainActor [weak self] in self?.fail(error) }
        }
    }

    private func reportConnectFailure(_ code: Int32) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let retryable = code == ENOENT || code == ECONNREFUSED
            guard endpoint.isDefault, retryable else {
                fail(NSError(domain: NSPOSIXErrorDomain, code: Int(code)))
                return
            }
            do {
                if !didStartDefault {
                    didStartDefault = true
                    startupAttemptsRemaining = 50
                    try await startDefaultDaemon()
                }
                guard startupAttemptsRemaining > 0 else {
                    fail(NSError(domain: NSPOSIXErrorDomain, code: Int(code)))
                    return
                }
                startupAttemptsRemaining -= 1
                state = .disconnected
                try await Task.sleep(for: .milliseconds(100))
                connect()
            } catch {
                fail(error)
            }
        }
    }
    #endif

    private func adoptConnectedSocket(
        _ socketFD: Int32,
        sshPID: pid_t = -1,
        sshStderrFD: Int32 = -1,
        peerCancel: (() -> Void)? = nil,
        peerTakeError: (() -> (denied: Bool, message: String)?)? = nil
    ) {
        disconnectTransport()
        fd = socketFD
        self.peerCancel = peerCancel
        self.peerTakeError = peerTakeError
        #if os(macOS)
        sshProxyPID = sshPID
        self.sshStderrFD = sshStderrFD
        sshStderrBuffer.removeAll(keepingCapacity: false)
        sshStderrPartialLine.removeAll(keepingCapacity: false)
        if case .ssh = transport { route = .ssh }
        if sshStderrFD >= 0 {
            let errSource = DispatchSource.makeReadSource(fileDescriptor: sshStderrFD, queue: ioQueue)
            sshStderrSource = errSource
            errSource.setEventHandler { [weak self] in self?.readSshStderr() }
            errSource.resume()
        }
        #endif
        state = .bootstrapping
        let generation = transportGeneration
        let read = DispatchSource.makeReadSource(fileDescriptor: socketFD, queue: ioQueue)
        readSource = read
        read.setEventHandler { [weak self] in self?.readReady(generation: generation) }
        read.resume()
        #if os(macOS)
        let capabilities = [
            MuxCapability.workspaceSync,
            MuxCapability.multiClient,
            MuxCapability.clipboard,
            MuxCapability.tspWindow,
        ]
        #else
        let capabilities = [
            MuxCapability.workspaceSync,
            MuxCapability.multiClient,
            MuxCapability.queuedInput,
            MuxCapability.tspWindow,
        ]
        #endif
        send(.clientHello(major: MuxProtocolVersion.major, capabilities: capabilities))
    }

    #if os(macOS)
    private func readSshStderr() {
        guard sshStderrFD >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(sshStderrFD, &buf, buf.count)
            if n > 0 {
                consumeSshStderr(buf.prefix(n))
                continue
            }
            if n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                flushSshStderrPartialLine()
                sshStderrSource?.cancel(); sshStderrSource = nil
                close(sshStderrFD); sshStderrFD = -1
                return
            }
            return
        }
    }

    /// Splits stderr into lines: `cterm-net` path reports update `route`; everything else is kept
    /// for the error shown if the connection fails.
    private func consumeSshStderr(_ bytes: ArraySlice<UInt8>) {
        sshStderrPartialLine.append(contentsOf: bytes)
        while let newline = sshStderrPartialLine.firstIndex(of: UInt8(ascii: "\n")) {
            let line = sshStderrPartialLine[sshStderrPartialLine.startIndex..<newline]
            if line.starts(with: Self.pathReportPrefix) {
                switch String(decoding: line.dropFirst(Self.pathReportPrefix.count), as: UTF8.self) {
                case "direct": route = .direct
                case "relay": route = .relay
                default: break
                }
            } else if sshStderrBuffer.count < 8192 {
                sshStderrBuffer.append(sshStderrPartialLine[sshStderrPartialLine.startIndex...newline])
            }
            sshStderrPartialLine.removeSubrange(sshStderrPartialLine.startIndex...newline)
        }
        if sshStderrPartialLine.count > 8192 { flushSshStderrPartialLine() }
    }

    private func flushSshStderrPartialLine() {
        if sshStderrBuffer.count < 8192 { sshStderrBuffer.append(sshStderrPartialLine) }
        sshStderrPartialLine.removeAll(keepingCapacity: false)
    }
    #endif

    private func readReady(generation: UInt64) {
        guard generation == transportGeneration,
              !frameDelivery.shouldPauseReads else { return }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = recv(fd, &buffer, buffer.count, 0)
            if count > 0 {
                do {
                    frameDelivery.append(contentsOf: try decoder.append(Data(buffer.prefix(count))))
                    if frameDelivery.shouldPauseReads {
                        suspendReadsForFrameDelivery()
                        scheduleFramePump(generation: generation)
                    }
                } catch {
                    fail(error)
                }
                return
            }
            if count == 0 {
                transportClosed()
                return
            }
            if errno == EAGAIN || errno == EWOULDBLOCK { return }
            if errno == EINTR { continue }
            transportClosed()
            return
        }
    }

    private func suspendReadsForFrameDelivery() {
        guard frameDelivery.shouldPauseReads, !readSourceSuspended,
              let readSource else { return }
        readSource.suspend()
        readSourceSuspended = true
    }

    private func resumeReadsAfterFrameDelivery() {
        guard frameDelivery.isEmpty, readSourceSuspended,
              let readSource else { return }
        readSource.resume()
        readSourceSuspended = false
    }

    private func scheduleFramePump(generation: UInt64) {
        guard generation == transportGeneration,
              !framePumpScheduled, !frameDelivery.isEmpty else { return }
        framePumpScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.pumpFrames(generation: generation)
        }
    }

    private func scheduleBlockedFrameRetry(generation: UInt64) {
        guard generation == transportGeneration,
              !framePumpScheduled, !frameDelivery.isEmpty else { return }
        framePumpScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(2)) { [weak self] in
            guard let self, generation == self.transportGeneration else { return }
            self.pumpFrames(generation: generation)
        }
    }

    private func pumpFrames(generation: UInt64) {
        guard generation == transportGeneration else { return }
        framePumpScheduled = false
        for _ in 0..<MuxFrameDeliveryPump.framesPerTurn {
            guard let frame = frameDelivery.first else { break }
            let delivered = handle(frame)
            // Handling displacement or a protocol error may tear down the old
            // transport and clear its queue.
            guard generation == transportGeneration else { return }
            if !delivered {
                scheduleBlockedFrameRetry(generation: generation)
                return
            }
            frameDelivery.removeFirst()
        }
        if frameDelivery.isEmpty {
            resumeReadsAfterFrameDelivery()
        } else {
            scheduleFramePump(generation: generation)
        }
    }

    private func handle(_ frame: MuxFrame) -> Bool {
        do {
            switch MuxFrameTag(rawValue: frame.tag) {
            case .control:
                let message = try MuxFrameEncoder.decodeControl(frame.payload)
                return handle(message)
            case .paneCheckpoint:
                let (paneID, generation, bytes) = try MuxFrameEncoder.decodePaneBytes(frame.payload)
                return delegate?.muxClient(
                    self, paneID: paneID, generation: generation, checkpoint: bytes
                ) ?? true
            case .paneDisplayLive:
                let (paneID, _, bytes) = try MuxFrameEncoder.decodePaneBytes(frame.payload)
                return delegate?.muxClient(self, paneID: paneID, liveDisplay: bytes) ?? true
            default:
                return true
            }
        } catch {
            fail(error)
            return true
        }
    }

    private func handle(_ message: MuxMessage) -> Bool {
        switch message {
        case .serverHello(let major, let serverInstance, let build, let capabilities):
            guard major == MuxProtocolVersion.major else {
                fail(MuxProtocolError.malformedMessage(
                    "The running cterm-mux speaks protocol \(major); this cTerm needs \(MuxProtocolVersion.major). Its sessions keep running; restart that server yourself once they are done."
                ))
                return true
            }
            serverBuild = build
            serverSupportsMultiClient = capabilities?.contains(MuxCapability.multiClient) == true
            serverSupportsQueuedInput = capabilities?.contains(MuxCapability.queuedInput) == true
            serverSupportsTspWindow = capabilities?.contains(MuxCapability.tspWindow) == true
            serverSupportsOmpFork = capabilities?.contains(MuxCapability.ompFork) == true
            let allowTakeover = allowTakeoverOnNextAttach
            allowTakeoverOnNextAttach = false
            let sameInstance = hasCompletedAttachForInstance && instance == serverInstance
            if sameInstance {
                replacedServerInstance = false
                send(.attach(kind: .resume, token: token))
            } else if allowTakeover || serverSupportsMultiClient {
                replacedServerInstance = instance != nil
                instance = serverInstance
                hasCompletedAttachForInstance = false
                token = UUID()
                send(.attach(kind: .newOrReplace, token: token))
            } else {
                state = .displaced
                disconnectTransport()
                delegate?.muxClientWasDisplaced(self)
            }
            return true
        case .attachManifest(let attached, let revision):
            hasCompletedAttachForInstance = true
            manifest = attached
            manifestRevision = revision ?? 0
            state = .bootstrapping
            delegate?.muxClient(self, attached: attached)
            return true
        case .attachReady:
            if let instance { state = .attached(instance) }
            didStartDefault = false
            startupAttemptsRemaining = 0
            reconnectDelayMilliseconds = 100
            delegate?.muxClientReady(self)
            return true
        case .structuralResult(_, let authoritative, _, let revision):
            manifest = authoritative
            if let revision { manifestRevision = revision }
            return delegate?.muxClient(self, received: message) ?? true
        case .workspaceSync(let synced, let revision, _):
            manifest = synced
            manifestRevision = revision
            return delegate?.muxClient(self, received: message) ?? true
        case .displaced:
            state = .displaced
            disconnectTransport()
            delegate?.muxClientWasDisplaced(self)
            return true
        case .attachRejected(let error) where error.code == "displaced" || error.code == "token":
            state = .displaced
            disconnectTransport()
            delegate?.muxClientWasDisplaced(self)
            return true
        default:
            return delegate?.muxClient(self, received: message) ?? true
        }
    }

    func send(_ message: MuxMessage) {
        do {
            let frame = try MuxFrameEncoder.control(message)
            #if os(iOS)
            if case .tspInteraction = message {
                enqueue(frame, bounded: false)
                return
            }
            #endif
            enqueue(frame)
        } catch { fail(error) }
    }

    @discardableResult
    func sendInput(_ data: Data, paneID: MuxPaneID) -> Bool {
        guard case .attached = state else { return false }
        guard !data.isEmpty else { return true }
        do {
            #if os(iOS)
            if data.count == 1, data.first == 0x03 {
                enqueue(try MuxFrameEncoder.paneBytes(
                    tag: serverSupportsQueuedInput ? .paneInterrupt : .paneInput,
                    paneID: paneID,
                    bytes: data
                ), priority: true, bounded: false)
                writeReady()
            } else {
                // Bound the frame, not the queue: a stop only has to wait
                // for a frame already in flight, not for an entire paste.
                let chunkSize = 64 * 1024
                var start = data.startIndex
                while start < data.endIndex {
                    let end = start + min(chunkSize, data.endIndex - start)
                    enqueue(try MuxFrameEncoder.paneBytes(
                        tag: .paneInput, paneID: paneID, bytes: data[start..<end]
                    ), bounded: false)
                    start = end
                }
            }
            #else
            // Legacy clients keep one external write atomic and bounded.
            guard data.count <= MuxLimits.paneInputQueueBytes else { return false }
            let frame = try MuxFrameEncoder.paneBytes(tag: .paneInput, paneID: paneID, bytes: data)
            guard outbound.boundedBytes <= MuxLimits.clientQueueBytes - frame.count else { return false }
            enqueue(frame)
            #endif
            return true
        } catch {
            fail(error)
            return false
        }
    }

    func commit(_ commit: MuxStructuralCommit) {
        guard canSendOperations else { return }
        var stamped = commit
        if stamped.baseRevision == nil {
            stamped.baseRevision = manifestRevision
        }
        send(.structuralCommit(stamped))
    }
    func updateLayout(_ manifest: MuxWorkspaceManifest) {
        guard canSendOperations else { return }
        send(.layoutUpdate(manifest, baseRevision: manifestRevision))
    }
    func resize(_ paneID: MuxPaneID, size: MuxPaneSize) {
        guard canSendOperations else { return }
        send(.paneResize(paneID: paneID, size: size))
    }
    func focus(_ paneID: MuxPaneID, focused: Bool) {
        guard canSendOperations else { return }
        send(.paneFocus(paneID: paneID, focused: focused))
    }
    func visibility(_ paneID: MuxPaneID, visible: Bool) {
        guard canSendOperations else { return }
        send(.paneVisibility(paneID: paneID, visible: visible))
    }
    func clear(_ paneID: MuxPaneID, kind: MuxClearKind) {
        guard canSendOperations else { return }
        send(.paneClear(paneID: paneID, kind: kind))
    }
    func paneReady(_ paneID: MuxPaneID, generation: UInt64) {
        guard canSendOperations else { return }
        send(.paneBootstrapReady(paneID: paneID, generation: generation))
    }

    func detach(finalManifest: MuxWorkspaceManifest, completion: @escaping () -> Void) {
        guard fd >= 0 else {
            completion()
            return
        }
        flushCompletion = completion
        send(.detach(finalManifest, baseRevision: manifestRevision))
        writeReady()
        finishFlushIfNeeded()
    }

    private func finishFlushIfNeeded() {
        guard outbound.isEmpty, let completion = flushCompletion else { return }
        flushCompletion = nil
        completion()
    }

    private func enqueue(_ data: Data, priority: Bool = false, bounded: Bool = true) {
        if bounded && outbound.boundedBytes > MuxLimits.clientQueueBytes - data.count {
            fail(MuxProtocolError.oversizedFrame(data.count))
            return
        }
        outbound.enqueue(data, priority: priority, bounded: bounded)
        if writeSource == nil, fd >= 0 {
            let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: ioQueue)
            writeSource = source
            source.setEventHandler { [weak self] in self?.writeReady() }
            source.resume()
        }
    }

    private func writeReady() {
        guard fd >= 0, !outbound.isEmpty else {
            writeSource?.cancel(); writeSource = nil
            return
        }
        let gen = transportGeneration
        let socket = fd
        let count = outbound.writeNext { data, _ in
            data.withUnsafeBytes { Darwin.send(socket, $0.baseAddress, $0.count, 0) }
        }
        if count < 0, errno != EAGAIN, errno != EWOULDBLOCK, errno != EINTR {
            Task { @MainActor [weak self] in
                guard let self, self.transportGeneration == gen else { return }
                self.transportClosed()
            }
            return
        }
        if outbound.isEmpty {
            writeSource?.cancel(); writeSource = nil
            finishFlushIfNeeded()
        }
    }

    private func transportClosed() {
        let hadAttachedInstance = hasCompletedAttachForInstance && instance != nil
        if !hasCompletedAttachForInstance {
            instance = nil
        }
        let peerErr = peerTakeError?()
        #if os(macOS)
        flushSshStderrPartialLine()
        let stderrText = String(decoding: sshStderrBuffer, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #else
        let stderrText = ""
        #endif
        disconnectTransport()
        guard !intentionallyDisconnected, !isBackgroundSuspended, state != .displaced else { return }
        if let peerErr, peerErr.denied, case .peer(let host) = transport {
            fail(MuxPeerError.dialFailed(host: host.name, detail: peerErr.message))
            return
        }
        if !hadAttachedInstance {
            switch transport {
            case .ssh(let host):
                #if os(macOS)
                let detail = "cterm-mux proxy on \(host) exited before the multiplexer handshake"
                    + (stderrText.isEmpty ? "." : ":\n\(stderrText)")
                fail(MuxSshError.sshFailed(detail))
                #else
                fail(MuxPeerError.dialFailed(host: host, detail: "SSH transport is unavailable on this platform."))
                #endif
                return
            case .peer(let host):
                #if os(iOS)
                let detail = peerErr?.message ?? ""
                if !detail.isEmpty {
                    onConnectionStatus?(detail)
                }
                #else
                let detail = peerErr?.message ?? stderrText.replacingOccurrences(of: "cterm-net: ", with: "")
                fail(MuxPeerError.dialFailed(host: host.name, detail: detail))
                return
                #endif
            case .unixSocket:
                break
            }
        }
        delegate?.muxClientTransportClosed(self)
        state = .disconnected
        let delay = reconnectDelayMilliseconds
        reconnectDelayMilliseconds = min(2_000, reconnectDelayMilliseconds * 2)
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delay))
            guard let self,
                  !Task.isCancelled,
                  !self.intentionallyDisconnected,
                  !self.isBackgroundSuspended,
                  state == .disconnected else { return }
            self.reconnectTask = nil
            #if os(iOS)
            connect(allowTakeover: instance == nil)
            #else
            connect(allowTakeover: true)
            #endif
        }
    }

    private func disconnectTransport() {
        reconnectTask?.cancel(); reconnectTask = nil
        #if os(macOS)
        sshConnectTask?.cancel(); sshConnectTask = nil
        #endif
        transportGeneration &+= 1
        if readSourceSuspended {
            readSource?.resume()
            readSourceSuspended = false
        }
        readSource?.cancel(); readSource = nil
        writeSource?.cancel(); writeSource = nil
        if fd >= 0 { close(fd); fd = -1 }
        let cancelPeer = peerCancel
        peerCancel = nil
        peerTakeError = nil
        cancelPeer?()
        #if os(macOS)
        sshStderrSource?.cancel(); sshStderrSource = nil
        if sshStderrFD >= 0 { close(sshStderrFD); sshStderrFD = -1 }
        route = nil
        if sshProxyPID > 0 {
            let pid = sshProxyPID
            sshProxyPID = -1
            _ = kill(pid, SIGTERM)
            reapDetachedChild(pid)
        }
        #endif
        outbound = MuxWriteQueue()
        decoder = MuxFrameDecoder()
        frameDelivery.removeAll()
        framePumpScheduled = false
        let completion = flushCompletion
        flushCompletion = nil
        completion?()
    }

    private func fail(_ error: Error) {
        disconnectTransport()
        state = .failed(error.localizedDescription)
        delegate?.muxClient(self, failed: error)
    }

    #if os(macOS)
    private func startDefaultDaemon() async throws {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/cterm-mux").path
        #if CTERM_DEV
        // The LaunchAgent label is shared with release; debug daemons stay detached.
        try spawnDetachedDaemon(helper: helper)
        #else
        let plist = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LaunchAgents/com.cmlad.cterm.mux.plist").path
        if FileManager.default.isExecutableFile(atPath: helper), FileManager.default.fileExists(atPath: plist) {
            do {
                try await startViaLaunchAgent(
                    plistName: "com.cmlad.cterm.mux.plist",
                    label: "com.cmlad.cterm.mux"
                )
                return
            } catch {
                // Fall back to a detached responsibility-disclaimed daemon when launchd
                // cannot spawn the agent (e.g. stale BTM bundle path, launchd throttle,
                // or disabled Background Items).
                try spawnDetachedDaemon(helper: helper)
                return
            }
        }
        try spawnDetachedDaemon(helper: helper)
        #endif
    }

    private func spawnDetachedDaemon(helper: String) throws {
        var child: pid_t = 0
        let result = helper.withCString { executable in
            cterm_spawn_detached_mux(executable, &child)
        }
        guard result == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(result)) }
        reapDetachedChild(child)
    }

    private func startViaLaunchAgent(plistName: String, label: String) async throws {
        let service = SMAppService.agent(plistName: plistName)
        if service.status == .notRegistered || service.status == .notFound {
            try service.register()
        }
        guard service.status == .enabled else {
            throw NSError(
                domain: "cterm.launchctl",
                code: Int(EACCES),
                userInfo: [NSLocalizedDescriptionKey: "LaunchAgent \(label) is not enabled (status \(service.status.rawValue))."]
            )
        }
        do {
            try await kickstartAndVerify(label: label)
        } catch {
            guard service.status == .enabled else { throw error }
            try? await service.unregister()
            try service.register()
            guard service.status == .enabled else { throw error }
            try await kickstartAndVerify(label: label)
        }
    }

    private func kickstartAndVerify(label: String) async throws {
        let target = "gui/\(getuid())/\(label)"
        _ = try await runLaunchctl(["kickstart", target], timeoutSeconds: 1.0)
        let deadline = ContinuousClock.now + .seconds(1)
        while true {
            let output = try await runLaunchctl(["print", target], timeoutSeconds: 1.0)
            switch MuxLaunchdSpawnState.parse(output) {
            case .pending:
                if ContinuousClock.now >= deadline { return }
                try await Task.sleep(for: .milliseconds(20))
            case .ran:
                return
            case .failed(let reason):
                throw NSError(
                    domain: "cterm.launchctl",
                    code: 78,
                    userInfo: [NSLocalizedDescriptionKey: "launchd failed to start \(label): \(reason)"]
                )
            }
        }
    }
    
    private func reapDetachedChild(_ child: pid_t) {
        guard child > 0 else { return }
        let source = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: ioQueue)
        detachedReapers[child] = source
        source.setEventHandler { [weak self, weak source] in
            var status: Int32 = 0
            while waitpid(child, &status, 0) < 0, errno == EINTR {}
            source?.cancel()
            self?.detachedReapers.removeValue(forKey: child)
        }
        source.resume()
    }

    private func runLaunchctl(_ arguments: [String], timeoutSeconds: Double) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                let stdout = Pipe()
                process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
                process.arguments = arguments
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = stdout
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                let deadline = Date().addingTimeInterval(timeoutSeconds)
                while process.isRunning, Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.01)
                }
                if process.isRunning {
                    process.terminate()
                    process.waitUntilExit()
                    continuation.resume(throwing: NSError(
                        domain: "cterm.launchctl",
                        code: Int(ETIMEDOUT),
                        userInfo: [NSLocalizedDescriptionKey: "launchctl \(arguments.first ?? "") timed out"]
                    ))
                    return
                }
                let data = stdout.fileHandleForReading.readDataToEndOfFile()
                let text = String(decoding: data, as: UTF8.self)
                if process.terminationStatus == 0 {
                    continuation.resume(returning: text)
                } else {
                    continuation.resume(throwing: NSError(
                        domain: "cterm.launchctl",
                        code: Int(process.terminationStatus),
                        userInfo: [NSLocalizedDescriptionKey: "launchctl exited with status \(process.terminationStatus)"]
                    ))
                }
            }
        }
    }

    private nonisolated func configureDescriptor(_ fd: Int32) -> Bool {
        let descriptorFlags = fcntl(fd, F_GETFD)
        guard descriptorFlags >= 0,
              fcntl(fd, F_SETFD, descriptorFlags | FD_CLOEXEC) == 0 else { return false }
        let statusFlags = fcntl(fd, F_GETFL)
        return statusFlags >= 0 && fcntl(fd, F_SETFL, statusFlags | O_NONBLOCK) == 0
    }

    private nonisolated func socketAddress(_ path: String) throws -> (address: sockaddr_un, length: socklen_t) {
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
        return (address, socklen_t(MemoryLayout<sa_family_t>.size + bytes.count))
    }
    #endif
}
