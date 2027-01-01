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
private let holderStreamSocketType: Int32 = SOCK_STREAM
private func holderDisableSigPipe(_ fd: Int32) {
    var one: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
}
#elseif canImport(Musl)
private let holderStreamSocketType: Int32 = SOCK_STREAM
private func holderDisableSigPipe(_ fd: Int32) {}
#else
private let holderStreamSocketType: Int32 = Int32(SOCK_STREAM.rawValue)
private func holderDisableSigPipe(_ fd: Int32) {}
#endif

nonisolated final class MuxPaneHolder: @unchecked Sendable {
    private struct OutboundChunk {
        var data: Data
        var offset: Int = 0
        var attachedFD: Int32 = -1
    }

    private enum TspTransferTarget {
        case live(
            transferID: UUID,
            kind: MuxHolderTspKind,
            hasTspState: Bool,
            chatSurfaceInfo: MuxHolderChatSurfaceInfo?,
            clearChatSurface: Bool?
        )
        case snapshot(snapshotID: UUID)
        case lazy(requestID: UUID)
    }

    private enum PendingItem {
        case encoded(data: Data, attachedFD: Int32)
        case tspTransfer(
            target: TspTransferTarget,
            updates: [MuxTspApplied],
            updateIndex: Int,
            payloadOffset: Int,
            trailingEvent: MuxHolderEvent?
        )

        var byteCost: Int {
            switch self {
            case .encoded(let data, _):
                return data.count
            case .tspTransfer(_, let updates, _, _, _):
                return updates.reduce(0) { $0 + $1.payload.count }
            }
        }
    }

    private final class Connection: @unchecked Sendable {
        let fd: Int32
        var decoder = MuxFrameDecoder()
        var readSource: DispatchSourceRead?
        var writeSource: DispatchSourceWrite?
        var handshakeTimer: DispatchSourceTimer?
        var pending: [PendingItem] = []
        var pendingIndex = 0
        var liveBudget = MuxLiveTransferBudget(limit: MuxLimits.holderOutboundQueueBytes)
        var outbound: [OutboundChunk] = []
        var outboundIndex = 0
        var outboundBytes = 0
        var writeArmed = false
        var pendingCancels = 2
        var closed = false
        var closeWhenDrained = false

        init(fd: Int32) {
            self.fd = fd
        }

        var hasPendingOutbound: Bool {
            outboundIndex < outbound.count || pendingIndex < pending.count
        }

        func closeAllAttachedFDs() {
            for i in outboundIndex..<outbound.count {
                if outbound[i].attachedFD >= 0 {
                    close(outbound[i].attachedFD)
                    outbound[i].attachedFD = -1
                }
            }
            for i in pendingIndex..<pending.count {
                if case .encoded(_, let fd) = pending[i], fd >= 0 {
                    close(fd)
                }
            }
            outbound.removeAll(keepingCapacity: false)
            outboundIndex = 0
            outboundBytes = 0
            pending.removeAll(keepingCapacity: false)
            pendingIndex = 0
            liveBudget = MuxLiveTransferBudget(limit: MuxLimits.holderOutboundQueueBytes)
        }
    }

    private let socketPath: String
    private let queue = DispatchQueue(label: "com.cmlad.cterm.mux.holder")
    private let stopped = DispatchSemaphore(value: 0)

    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var unstagedTimer: DispatchSourceTimer?
    private var retainedTimer: DispatchSourceTimer?

    private var pendingConnections: [ObjectIdentifier: Connection] = [:]
    private var activeConnection: Connection?

    private var endpointPath: String?
    private var workspaceInstance: UUID?
    private var pane: MuxPane?
    private var isVisible = false
    private var ptyOutputEnabled = false
    private var stagingInFlight = false
    private var terminating = false
    private var finished = false

    private var lastReportedRetainedBytes: Int = -1
    private var lastReportedTitle = ""
    private var lastReportedAtPrompt = false
    private var lastReportedAwaitingOutput = false
    private var lastReportedOutputSeq: UInt64 = 0
    private var lastReportedMetadata: MuxProcessMetadata?
    private var lastReportedChatInfo: MuxHolderChatSurfaceInfo?
    private var lastTspUpdateSequence: UInt64 = 0
    private var boundSocketDev: dev_t = 0
    private var boundSocketIno: ino_t = 0
    private var legacyRestoreIterators: [UUID: AnyIterator<MuxTspApplied>] = [:]

    init(socketPath: String) {
        self.socketPath = socketPath
    }

    func run() throws {
        try queue.sync {
            try openListener()
            installTimers()
        }
        stopped.wait()
    }

    func stopAndTerminate() {
        queue.async { [weak self] in
            self?.beginTermination()
        }
    }

    private func openListener() throws {
        try MuxEndpoint.validateSocketPath(socketPath)

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw MuxProtocolError.invalidEndpoint("holder socket path is too long")
        }
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: bytes.count) { destination in
                for (index, byte) in bytes.enumerated() { destination[index] = byte }
            }
        }
        let pathOffset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path) ?? MemoryLayout<sa_family_t>.size
        let length = socklen_t(pathOffset + bytes.count)

        // Never replace a live listener at `socketPath`; only unlink confirmed-dead ECONNREFUSED sockets.
        var existingStat = stat()
        if lstat(socketPath, &existingStat) == 0 {
            guard (existingStat.st_mode & S_IFMT) == S_IFSOCK else {
                throw MuxServer.ServerError.endpoint("holder socket path exists and is not a socket: \(socketPath)")
            }
            let probeFD = socket(AF_UNIX, holderStreamSocketType, 0)
            if probeFD >= 0 {
                defer { close(probeFD) }
                let probeFlags = fcntl(probeFD, F_GETFL)
                if probeFlags >= 0 { _ = fcntl(probeFD, F_SETFL, probeFlags | O_NONBLOCK) }
                let rc = withUnsafePointer(to: address) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        connect(probeFD, $0, length)
                    }
                }
                if rc == 0 || errno != ECONNREFUSED {
                    throw MuxServer.ServerError.endpoint("holder socket is already active: \(socketPath)")
                }
            }
            guard unlink(socketPath) == 0 || errno == ENOENT else {
                throw MuxServer.ServerError.socket(errno)
            }
        } else if errno != ENOENT {
            throw MuxServer.ServerError.socket(errno)
        }

        let fd = socket(AF_UNIX, holderStreamSocketType, 0)
        guard fd >= 0 else {
            throw MuxServer.ServerError.socket(errno)
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

        let oldMask = umask(0o177)
        let bound = withUnsafePointer(to: address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length)
            }
        }
        let bindErr = errno
        _ = umask(oldMask)
        guard bound == 0 else {
            close(fd)
            throw MuxServer.ServerError.socket(bindErr)
        }
        _ = chmod(socketPath, 0o600)
        var boundStat = stat()
        if lstat(socketPath, &boundStat) == 0 {
            boundSocketDev = boundStat.st_dev
            boundSocketIno = boundStat.st_ino
        }
        guard listen(fd, 8) == 0 else {
            let err = errno
            close(fd)
            unlinkOwnedSocket()
            throw MuxServer.ServerError.socket(err)
        }

        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        acceptSource = source
        source.setEventHandler { [weak self] in self?.acceptReady() }
        source.setCancelHandler { close(fd) }
        source.resume()
    }

    private func installTimers() {
        let unstaged = DispatchSource.makeTimerSource(queue: queue)
        unstagedTimer = unstaged
        unstaged.schedule(deadline: .now() + 10)
        unstaged.setEventHandler { [weak self] in
            guard let self, self.pane == nil else { return }
            self.beginTermination()
        }
        unstaged.resume()

        let retained = DispatchSource.makeTimerSource(queue: queue)
        retainedTimer = retained
        retained.schedule(deadline: .now() + 1, repeating: .seconds(1))
        retained.setEventHandler { [weak self] in
            guard let self, let pane = self.pane, self.activeConnection != nil else { return }
            let usage = pane.retainedMemoryUsage()
            if usage != self.lastReportedRetainedBytes {
                self.lastReportedRetainedBytes = usage
                self.sendEventToActive(.stateUpdate(
                    size: nil,
                    metadata: nil,
                    retainedTitle: nil,
                    atPrompt: nil,
                    awaitingOutputAfterInput: nil,
                    outputSequence: nil,
                    lastOutputAgeMs: nil,
                    hasTspState: nil,
                    tspChatSurfaceInfo: nil,
                    clearChatSurface: nil,
                    retainedMemoryBytes: usage,
                    prePublishOverflowed: nil
                ))
            }
        }
        retained.resume()
    }

    private func acceptReady() {
        while !terminating {
            var storage = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let clientFD = withUnsafeMutablePointer(to: &storage) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFD, $0, &length)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)
            let flags = fcntl(clientFD, F_GETFL)
            if flags >= 0 { _ = fcntl(clientFD, F_SETFL, flags | O_NONBLOCK) }
            holderDisableSigPipe(clientFD)

            let conn = Connection(fd: clientFD)
            let key = ObjectIdentifier(conn)
            pendingConnections[key] = conn

            let readSource = DispatchSource.makeReadSource(fileDescriptor: clientFD, queue: queue)
            conn.readSource = readSource
            readSource.setEventHandler { [weak self, weak conn] in
                guard let self, let conn else { return }
                self.readReady(conn)
            }
            readSource.setCancelHandler { [conn] in
                conn.pendingCancels -= 1
                if conn.pendingCancels == 0 { close(clientFD) }
            }

            let writeSource = DispatchSource.makeWriteSource(fileDescriptor: clientFD, queue: queue)
            conn.writeSource = writeSource
            writeSource.setEventHandler { [weak self, weak conn] in
                guard let self, let conn else { return }
                self.writeReady(conn)
            }
            writeSource.setCancelHandler { [conn] in
                conn.pendingCancels -= 1
                if conn.pendingCancels == 0 { close(clientFD) }
            }

            let timer = DispatchSource.makeTimerSource(queue: queue)
            conn.handshakeTimer = timer
            timer.schedule(deadline: .now() + 2)
            timer.setEventHandler { [weak self, weak conn] in
                guard let self, let conn else { return }
                self.closeConnection(conn)
            }
            timer.resume()
            readSource.resume()
        }
    }

    private func readReady(_ conn: Connection) {
        guard !conn.closed else { return }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var budget = 8
        while budget > 0, !conn.closed {
            budget -= 1
            let n = recv(conn.fd, &buffer, buffer.count, 0)
            if n > 0 {
                do {
                    let frames = try conn.decoder.append(Data(bytes: buffer, count: n))
                    for frame in frames {
                        guard !conn.closed else { return }
                        handleFrame(frame, from: conn)
                    }
                } catch {
                    closeConnection(conn)
                    return
                }
            } else if n == 0 {
                closeConnection(conn)
                return
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            } else {
                closeConnection(conn)
                return
            }
        }
    }

    private func writeReady(_ conn: Connection) {
        guard !conn.closed else { return }
        pumpPending(conn)
        while !conn.closed && conn.outboundIndex < conn.outbound.count {
            var chunk = conn.outbound[conn.outboundIndex]
            let remaining = chunk.data.count - chunk.offset
            let written: Int = chunk.data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return 0 }
                return cterm_socket_send_with_fd(
                    conn.fd,
                    base.advanced(by: chunk.offset),
                    remaining,
                    chunk.attachedFD
                )
            }
            if written > 0 {
                if chunk.attachedFD >= 0 {
                    close(chunk.attachedFD)
                    chunk.attachedFD = -1
                }
                chunk.offset += written
                conn.outboundBytes -= written
                if chunk.offset >= chunk.data.count {
                    conn.outbound[conn.outboundIndex] = OutboundChunk(data: Data())
                    conn.outboundIndex += 1
                    pumpPending(conn)
                } else {
                    conn.outbound[conn.outboundIndex] = chunk
                    break
                }
            } else if written < 0, errno == EINTR {
                continue
            } else if written < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                break
            } else {
                closeConnection(conn)
                return
            }
        }

        if conn.outboundIndex >= conn.outbound.count {
            conn.outbound.removeAll(keepingCapacity: false)
            conn.outboundIndex = 0
            conn.outboundBytes = 0
            if conn.pendingIndex >= conn.pending.count {
                if conn.writeArmed {
                    conn.writeSource?.suspend()
                    conn.writeArmed = false
                }
                if conn.closeWhenDrained {
                    closeConnection(conn)
                }
            }
        } else if conn.outboundIndex >= 64, conn.outboundIndex * 2 >= conn.outbound.count {
            conn.outbound.removeFirst(conn.outboundIndex)
            conn.outboundIndex = 0
        }
    }

    private func enqueuePending(_ item: PendingItem, to conn: Connection) {
        guard !conn.closed else {
            if case .encoded(_, let fd) = item, fd >= 0 { close(fd) }
            return
        }
        guard conn.liveBudget.enqueue(bytes: item.byteCost, occupiedBytes: conn.outboundBytes) else {
            if case .encoded(_, let fd) = item, fd >= 0 { close(fd) }
            closeConnection(conn)
            return
        }
        conn.pending.append(item)
        pumpPending(conn)
        if !conn.closed, conn.outboundIndex < conn.outbound.count {
            if !conn.writeArmed {
                conn.writeSource?.resume()
                conn.writeArmed = true
            }
            writeReady(conn)
        }
    }

    private func pumpPending(_ conn: Connection) {
        while !conn.closed, conn.pendingIndex < conn.pending.count {
            let item = conn.pending[conn.pendingIndex]
            switch item {
            case .encoded(let data, let attachedFD):
                guard data.count <= MuxLimits.holderOutboundQueueBytes - conn.outboundBytes else {
                    return
                }
                conn.outbound.append(OutboundChunk(data: data, offset: 0, attachedFD: attachedFD))
                conn.outboundBytes += data.count
                conn.pending[conn.pendingIndex] = .encoded(data: Data(), attachedFD: -1)
                conn.pendingIndex += 1
                conn.liveBudget.completeActive()

            case .tspTransfer(let target, let updates, var updateIndex, var payloadOffset, let trailingEvent):
                // Wait for headroom before encoding the next chunk (512 KiB payload + JSON/base64 overhead ~720 KiB).
                let minHeadroom = MuxLimits.holderChunkBytes * 2
                if conn.outboundBytes > 0 && MuxLimits.holderOutboundQueueBytes - conn.outboundBytes < minHeadroom {
                    return
                }
                if updateIndex < updates.count {
                    let update = updates[updateIndex]
                    let step = MuxLimits.holderChunkBytes
                    let end = min(update.payload.count, payloadOffset + step)
                    let isFinal = end == update.payload.count
                    let chunkUpdate = MuxTspApplied(
                        paneID: update.paneID,
                        surfaceID: update.surfaceID,
                        incarnation: update.incarnation,
                        producerSequence: update.producerSequence,
                        updateSequence: update.updateSequence,
                        offset: payloadOffset,
                        final: isFinal,
                        transient: update.transient,
                        payload: update.payload.subdata(in: payloadOffset..<end),
                        reset: payloadOffset == 0 ? update.reset : false,
                        removedBlobIDs: isFinal ? update.removedBlobIDs : [],
                        lazyHeader: payloadOffset == 0 ? update.lazyHeader : nil
                    )
                    let event: MuxHolderEvent
                    switch target {
                    case .live(let transferID, let kind, let hasTsp, let chatInfo, let clearChat):
                        let isFirst = payloadOffset == 0
                        event = .tspAppliedChunk(
                            transferID: transferID,
                            update: chunkUpdate,
                            kind: isFirst ? kind : nil,
                            hasTspState: isFirst ? hasTsp : nil,
                            chatSurfaceInfo: isFirst ? chatInfo : nil,
                            clearChatSurface: isFirst ? clearChat : nil
                        )
                    case .snapshot(let snapshotID):
                        event = .snapshotTspChunk(snapshotID: snapshotID, update: chunkUpdate, done: false)
                    case .lazy(let requestID):
                        event = .tspLazyTransferChunk(requestID: requestID, update: chunkUpdate)
                    }
                    guard let encoded = try? MuxHolderFrameCodec.encodeEvent(event) else {
                        closeConnection(conn)
                        return
                    }
                    guard encoded.count <= MuxLimits.holderOutboundQueueBytes - conn.outboundBytes else {
                        return
                    }
                    conn.outbound.append(OutboundChunk(data: encoded, offset: 0, attachedFD: -1))
                    conn.outboundBytes += encoded.count
                    if isFinal {
                        updateIndex += 1
                        payloadOffset = 0
                    } else {
                        payloadOffset = end
                    }
                    if updateIndex >= updates.count && trailingEvent == nil {
                        conn.pending[conn.pendingIndex] = .encoded(data: Data(), attachedFD: -1)
                        conn.pendingIndex += 1
                        conn.liveBudget.completeActive()
                    } else {
                        conn.pending[conn.pendingIndex] = .tspTransfer(
                            target: target,
                            updates: updates,
                            updateIndex: updateIndex,
                            payloadOffset: payloadOffset,
                            trailingEvent: trailingEvent
                        )
                    }
                } else if let trailingEvent {
                    guard let encoded = try? MuxHolderFrameCodec.encodeEvent(trailingEvent) else {
                        closeConnection(conn)
                        return
                    }
                    guard encoded.count <= MuxLimits.holderOutboundQueueBytes - conn.outboundBytes else {
                        return
                    }
                    conn.outbound.append(OutboundChunk(data: encoded, offset: 0, attachedFD: -1))
                    conn.outboundBytes += encoded.count
                    conn.pending[conn.pendingIndex] = .encoded(data: Data(), attachedFD: -1)
                    conn.pendingIndex += 1
                    conn.liveBudget.completeActive()
                } else {
                    conn.pending[conn.pendingIndex] = .encoded(data: Data(), attachedFD: -1)
                    conn.pendingIndex += 1
                    conn.liveBudget.completeActive()
                }
            }
        }
        if conn.pendingIndex >= conn.pending.count {
            conn.pending.removeAll(keepingCapacity: false)
            conn.pendingIndex = 0
        } else if conn.pendingIndex >= 64, conn.pendingIndex * 2 >= conn.pending.count {
            conn.pending.removeFirst(conn.pendingIndex)
            conn.pendingIndex = 0
        }
    }

    private func enqueue(_ data: Data, attachedFD: Int32 = -1, to conn: Connection) {
        enqueuePending(.encoded(data: data, attachedFD: attachedFD), to: conn)
    }

    private func sendEvent(_ event: MuxHolderEvent, attachedFD: Int32 = -1, to conn: Connection) {
        do {
            let encoded = try MuxHolderFrameCodec.encodeEvent(event)
            enqueue(encoded, attachedFD: attachedFD, to: conn)
        } catch {
            if attachedFD >= 0 { close(attachedFD) }
            closeConnection(conn)
        }
    }

    private func sendEventToActive(_ event: MuxHolderEvent, attachedFD: Int32 = -1) {
        guard let conn = activeConnection else {
            if attachedFD >= 0 { close(attachedFD) }
            return
        }
        sendEvent(event, attachedFD: attachedFD, to: conn)
    }

    private func closeConnection(_ conn: Connection) {
        guard !conn.closed else { return }
        conn.closed = true
        conn.handshakeTimer?.cancel()
        conn.handshakeTimer = nil
        conn.closeAllAttachedFDs()

        let key = ObjectIdentifier(conn)
        pendingConnections.removeValue(forKey: key)

        let wasActive = activeConnection === conn
        if wasActive {
            activeConnection = nil
            legacyRestoreIterators.removeAll(keepingCapacity: false)
            isVisible = false
            ptyOutputEnabled = false
            if let pane {
                pane.denyClipboardRequests()
                pane.setFocus(false)
                pane.setVisibility(false)
            }
        }

        conn.readSource?.cancel()
        conn.readSource = nil
        if let writeSource = conn.writeSource {
            if !conn.writeArmed {
                writeSource.resume()
                conn.writeArmed = true
            }
            writeSource.cancel()
            conn.writeSource = nil
        }
    }

    private func handleFrame(_ frame: MuxFrame, from conn: Connection) {
        guard let tag = MuxHolderFrameTag(rawValue: frame.tag) else {
            closeConnection(conn)
            return
        }
        if activeConnection !== conn {
            guard tag == .control,
                  let command = try? MuxHolderFrameCodec.decodeCommand(frame.payload),
                  case .hello(let protoVer, let minVer, let reqEndpointPath) = command else {
                closeConnection(conn)
                return
            }
            handleHello(
                protocolVersion: protoVer,
                minVersion: minVer,
                endpointPath: reqEndpointPath,
                from: conn
            )
            return
        }

        switch tag {
        case .control:
            guard let command = try? MuxHolderFrameCodec.decodeCommand(frame.payload) else {
                closeConnection(conn)
                return
            }
            handleCommand(command, from: conn)
        case .input:
            guard let pane,
                  let (originatorID, bytes) = try? MuxHolderFrameCodec.decodeInput(frame.payload) else {
                return
            }
            let result = pane.input(bytes, queued: false)
            switch result {
            case .accepted:
                pushStateDeltasIfChanged(pane)
            case .backpressured:
                sendEvent(.inputRejected(originatorID: originatorID, reason: "backpressured"), to: conn)
            case .closed:
                sendEvent(.inputRejected(originatorID: originatorID, reason: "closed"), to: conn)
            }
        case .inputQueued:
            guard let pane else { return }
            _ = pane.input(frame.payload, queued: true)
            pushStateDeltasIfChanged(pane)
        case .interrupt:
            pane?.interrupt(frame.payload)
        case .display, .ptyOutput:
            closeConnection(conn)
        }
    }

    private func handleHello(
        protocolVersion: Int,
        minVersion: Int,
        endpointPath reqEndpointPath: String,
        from conn: Connection
    ) {
        var peerErr: Int32 = 0
        let peerUID = cterm_socket_peer_uid(conn.fd, &peerErr)
        guard peerErr == 0, peerUID == getuid() else {
            conn.closeWhenDrained = true
            sendEvent(.helloRejected(reason: "peer UID mismatch"), to: conn)
            return
        }
        guard let negotiated = MuxHolderProtocolVersion.negotiate(
            coordinatorCurrent: protocolVersion,
            coordinatorMin: minVersion
        ) else {
            conn.closeWhenDrained = true
            sendEvent(.helloRejected(
                reason: "incompatible holder protocol version \(protocolVersion) (min \(minVersion))"
            ), to: conn)
            return
        }
        let canonicalReq = (reqEndpointPath as NSString).standardizingPath
        if let expectedEndpoint = self.endpointPath, expectedEndpoint != canonicalReq {
            conn.closeWhenDrained = true
            sendEvent(.helloRejected(reason: "endpoint mismatch"), to: conn)
            return
        }

        // Authentication succeeded: promote this connection and evict any prior active connection.
        pendingConnections.removeValue(forKey: ObjectIdentifier(conn))
        conn.handshakeTimer?.cancel()
        conn.handshakeTimer = nil

        if let prior = activeConnection {
            closeConnection(prior)
        }
        activeConnection = conn
        isVisible = false
        ptyOutputEnabled = false
        if let pane {
            pane.denyClipboardRequests()
            pane.setFocus(false)
            pane.setVisibility(false)
            recordBaselineState(pane)
        }
        sendEvent(.helloAck(
            protocolVersion: negotiated,
            paneID: pane?.id,
            endpointPath: self.endpointPath,
            workspaceInstance: self.workspaceInstance,
            staged: pane != nil,
            state: pane.map(makeState),
            build: MuxProtocolVersion.daemonBuildTag
        ), to: conn)
    }

    private func handleCommand(_ command: MuxHolderCommand, from conn: Connection) {
        switch command {
        case .hello:
            closeConnection(conn)
        case .stage(let request):
            handleStage(request, from: conn)
        case .publish(let requestID, let replayPrePublish):
            handlePublish(requestID: requestID, replayPrePublish: replayPrePublish, from: conn)
        case .resize(let size):
            pane?.resize(size)
        case .setFocus(let focused):
            pane?.setFocus(focused)
        case .setVisibility(let visible):
            isVisible = visible
            pane?.setVisibility(visible)
        case .setPtyOutputEnabled(let enabled):
            ptyOutputEnabled = enabled
        case .clear(let kind):
            pane?.clear(kind)
        case .tspInteraction(let interaction, let queued):
            pane?.handleTspInteraction(interaction, queued: queued)
        case .tspRendered(let rendered):
            pane?.tspRendered(rendered)
        case .clipboardChunk(let chunk):
            pane?.appendClipboardResponse(chunk)
        case .clipboardResponse(let response):
            pane?.completeClipboard(requestID: response.requestID, response: response)
        case .denyClipboardRequests:
            pane?.denyClipboardRequests()
        case .refreshMetadata:
            guard let pane else { return }
            pane.refreshProcessMetadata()
            pushStateDeltasIfChanged(pane)
        case .reclaimRetained(let target):
            guard let pane else { return }
            _ = pane.reclaimRetainedState(toward: target)
            let usage = pane.retainedMemoryUsage()
            if usage != lastReportedRetainedBytes {
                lastReportedRetainedBytes = usage
                sendEvent(.stateUpdate(
                    size: nil,
                    metadata: nil,
                    retainedTitle: nil,
                    atPrompt: nil,
                    awaitingOutputAfterInput: nil,
                    outputSequence: nil,
                    lastOutputAgeMs: nil,
                    hasTspState: nil,
                    tspChatSurfaceInfo: nil,
                    clearChatSurface: nil,
                    retainedMemoryBytes: usage,
                    prePublishOverflowed: nil
                ), to: conn)
            }
        case .terminate:
            beginTermination()
        case .controlSend(let requestID, let data):
            guard let pane else {
                sendEvent(.controlSendResult(requestID: requestID, status: "closed", outputSequence: nil), to: conn)
                return
            }
            let seq = pane.outputSequence
            let result = pane.input(data, queued: false)
            let status: String
            switch result {
            case .accepted: status = "accepted"
            case .backpressured: status = "backpressured"
            case .closed: status = "closed"
            }
            pushStateDeltasIfChanged(pane)
            sendEvent(.controlSendResult(requestID: requestID, status: status, outputSequence: seq), to: conn)
        case .readScreen(let requestID, let format, let scrollback, let lines):
            handleReadScreen(
                requestID: requestID,
                format: format,
                scrollback: scrollback,
                lines: lines,
                from: conn
            )
        case .controlSubscribeBoundary(let requestID, let includeScreen):
            handleControlSubscribeBoundary(
                requestID: requestID,
                includeScreen: includeScreen,
                from: conn
            )
        case .requestSnapshot(let snapshotID, let includeLegacyTsp):
            handleRequestSnapshot(snapshotID: snapshotID, includeLegacyTsp: includeLegacyTsp, from: conn)
        case .snapshotTspNext(let snapshotID):
            handleSnapshotTspNext(snapshotID: snapshotID, from: conn)
        case .snapshotTspCancel(let snapshotID):
            legacyRestoreIterators.removeValue(forKey: snapshotID)
        case .tspLazyRestoreHeader(let requestID, let sentBlobIDs):
            handleTspLazyRestoreHeader(requestID: requestID, sentBlobIDs: sentBlobIDs, from: conn)
        case .tspLazyRestoreMainChild(let requestID, let surfaceID, let incarnation, let childID, let beforeID, let sentBlobIDs):
            handleTspLazyRestoreMainChild(
                requestID: requestID,
                surfaceID: surfaceID,
                incarnation: incarnation,
                childID: childID,
                beforeID: beforeID,
                sentBlobIDs: sentBlobIDs,
                from: conn
            )
        case .tspLazyBlobIfNeeded(let requestID, let blobID, let loadedChatChildIDs, let sentBlobIDs):
            handleTspLazyBlobIfNeeded(
                requestID: requestID,
                blobID: blobID,
                loadedChatChildIDs: loadedChatChildIDs,
                sentBlobIDs: sentBlobIDs,
                from: conn
            )
        case .tspLazyBlobUpdates(let requestID, let blobIDs, let sentBlobIDs):
            handleTspLazyBlobUpdates(
                requestID: requestID,
                blobIDs: blobIDs,
                sentBlobIDs: sentBlobIDs,
                from: conn
            )
        case .tspTopLevelMainChildID(let requestID, let surfaceID, let incarnation, let nodeID):
            let childID = pane?.tspTopLevelMainChildID(
                surfaceID: surfaceID,
                incarnation: incarnation,
                nodeID: nodeID
            )
            sendEvent(.tspTopLevelMainChildIDResult(requestID: requestID, childID: childID), to: conn)
        case .tspSearchUnloaded(let requestID, let surfaceID, let incarnation, let childIDs, let query):
            let result = pane?.tspSearchUnloaded(
                surfaceID: surfaceID,
                incarnation: incarnation,
                childIDs: childIDs,
                query: query
            ) ?? (total: 0, hits: [])
            sendEvent(.tspSearchUnloadedResult(requestID: requestID, total: result.total, hits: result.hits), to: conn)
        }
    }

    private func handleStage(_ request: MuxHolderStageRequest, from conn: Connection) {
        guard pane == nil, !stagingInFlight else {
            sendEvent(.stageResult(ok: false, error: "holder is already staged", state: nil), to: conn)
            return
        }
        stagingInFlight = true
        unstagedTimer?.cancel()
        unstagedTimer = nil
        endpointPath = (request.endpointPath as NSString).standardizingPath
        workspaceInstance = request.workspaceInstance

        MuxPane.stage(
            launch: request.launch,
            inheritedWorkingDirectory: request.inheritedWorkingDirectory,
            programVersion: request.programVersion,
            muxSocketPath: request.muxSocketPath,
            capturePrePublish: request.capturePrePublish,
            retainAfterExit: request.retainAfterExit,
            queue: queue
        ) { [weak self, weak conn] result in
            guard let self else { return }
            self.stagingInFlight = false
            switch result {
            case .success(let stagedPane):
                guard !self.terminating, let conn, self.activeConnection === conn else {
                    // Coordinator disconnected or holder is terminating before `.stageResult` could
                    // be delivered; terminate the unpublished pane immediately so it never orphans.
                    self.pane = stagedPane
                    if self.terminating {
                        if stagedPane.exitedStatus != nil {
                            self.finishExit()
                        } else {
                            stagedPane.onReaped = { [weak self] in self?.finishExit() }
                            stagedPane.terminate()
                        }
                    } else {
                        self.beginTermination()
                    }
                    return
                }
                self.pane = stagedPane
                self.installPaneCallbacks(stagedPane)
                self.recordBaselineState(stagedPane)
                self.sendEvent(
                    .stageResult(ok: true, error: nil, state: self.makeState(stagedPane)),
                    to: conn
                )
            case .failure(let error):
                if self.terminating {
                    self.finishExit()
                    return
                }
                if let conn, self.activeConnection === conn {
                    conn.closeWhenDrained = true
                    self.sendEvent(
                        .stageResult(ok: false, error: error.localizedDescription, state: nil),
                        to: conn
                    )
                }
                self.queue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
                    self?.beginTermination()
                }
            }
        }
    }

    private func handlePublish(requestID: UUID, replayPrePublish: Bool, from conn: Connection) {
        guard let pane else {
            sendEvent(.publishAck(requestID: requestID), to: conn)
            return
        }
        if pane.published {
            sendEvent(.publishAck(requestID: requestID), to: conn)
            return
        }
        pane.publish(
            replayPrePublishTo: { [weak self, weak conn] data in
                guard let self, let conn, replayPrePublish, !data.isEmpty else { return }
                let chunks = MuxHolderFrameCodec.splitData(data)
                var offset = 0
                for (index, chunk) in chunks.enumerated() {
                    let isFinal = index == chunks.count - 1
                    self.sendEvent(
                        .prePublishChunk(requestID: requestID, offset: offset, final: isFinal, data: chunk),
                        to: conn
                    )
                    offset += chunk.count
                }
            },
            onPublishComplete: { [weak self, weak conn] in
                guard let self, let conn else { return }
                self.sendEvent(.publishAck(requestID: requestID), to: conn)
            }
        )
        pushStateDeltasIfChanged(pane)
    }

    private func handleReadScreen(
        requestID: UUID,
        format: MuxScreenFormat,
        scrollback: Bool,
        lines: Int?,
        from conn: Connection
    ) {
        guard let pane else {
            sendEvent(.readScreenResult(
                requestID: requestID,
                rows: nil,
                columns: nil,
                scrollbackRows: nil,
                exitedStatus: nil,
                errorCode: "notFound",
                errorMessage: "pane is not staged"
            ), to: conn)
            return
        }
        do {
            let result = try pane.readScreen(format: format, scrollback: scrollback, lines: lines)
            if !result.data.isEmpty {
                let chunks = MuxHolderFrameCodec.splitData(result.data)
                var offset = 0
                for (index, chunk) in chunks.enumerated() {
                    sendEvent(.screenChunk(
                        requestID: requestID,
                        offset: offset,
                        final: index == chunks.count - 1,
                        data: chunk
                    ), to: conn)
                    offset += chunk.count
                }
            }
            sendEvent(.readScreenResult(
                requestID: requestID,
                rows: result.rows,
                columns: result.columns,
                scrollbackRows: result.scrollbackRows,
                exitedStatus: pane.exitedStatus,
                errorCode: nil,
                errorMessage: nil
            ), to: conn)
        } catch MuxPane.PaneError.screenTooLarge {
            sendEvent(.readScreenResult(
                requestID: requestID,
                rows: nil,
                columns: nil,
                scrollbackRows: nil,
                exitedStatus: nil,
                errorCode: "screenTooLarge",
                errorMessage: MuxPane.PaneError.screenTooLarge.localizedDescription
            ), to: conn)
        } catch {
            sendEvent(.readScreenResult(
                requestID: requestID,
                rows: nil,
                columns: nil,
                scrollbackRows: nil,
                exitedStatus: nil,
                errorCode: "readScreen",
                errorMessage: error.localizedDescription
            ), to: conn)
        }
    }

    private func handleControlSubscribeBoundary(
        requestID: UUID,
        includeScreen: Bool,
        from conn: Connection
    ) {
        guard let pane else {
            closeConnection(conn)
            return
        }
        var hasScreen = false
        if includeScreen,
           let result = try? pane.readScreen(format: .vt, scrollback: false, lines: nil),
           !result.data.isEmpty {
            hasScreen = true
            let chunks = MuxHolderFrameCodec.splitData(result.data)
            var offset = 0
            for (index, chunk) in chunks.enumerated() {
                sendEvent(.screenChunk(
                    requestID: requestID,
                    offset: offset,
                    final: index == chunks.count - 1,
                    data: chunk
                ), to: conn)
                offset += chunk.count
            }
        }
        sendEvent(.controlSubscribeBoundaryResult(
            requestID: requestID,
            state: makeState(pane),
            hasScreen: hasScreen
        ), to: conn)
        // Arm raw PTY forwarding at the exact capture boundary so bytes emitted between
        // screen capture and coordinator reply are never lost.
        ptyOutputEnabled = true
    }

    private func handleRequestSnapshot(
        snapshotID: UUID,
        includeLegacyTsp: Bool,
        from conn: Connection
    ) {
        guard let pane else {
            sendEvent(.snapshotBoundary(
                snapshotID: snapshotID,
                size: .initial,
                metadata: MuxProcessMetadata(
                    foregroundPID: nil,
                    executableBasename: nil,
                    workingDirectory: nil,
                    echoEnabled: true
                ),
                exitStatus: nil,
                shouldRetainInViewerOnExit: false,
                hasCheckpointFD: false,
                hasLegacyTsp: false,
                error: "pane is not staged"
            ), to: conn)
            return
        }
        pane.refreshProcessMetadata()
        do {
            let fd = try pane.checkpointSpool()
            if includeLegacyTsp {
                legacyRestoreIterators[snapshotID] = pane.tspRestoreUpdateIterator()
            } else {
                legacyRestoreIterators.removeValue(forKey: snapshotID)
            }
            pushStateDeltasIfChanged(pane)
            sendEvent(.snapshotBoundary(
                snapshotID: snapshotID,
                size: pane.size,
                metadata: pane.metadata,
                exitStatus: pane.exitedStatus,
                shouldRetainInViewerOnExit: pane.shouldRetainInViewerOnExit,
                hasCheckpointFD: true,
                hasLegacyTsp: includeLegacyTsp,
                error: nil
            ), attachedFD: fd, to: conn)
        } catch {
            sendEvent(.snapshotBoundary(
                snapshotID: snapshotID,
                size: pane.size,
                metadata: pane.metadata,
                exitStatus: pane.exitedStatus,
                shouldRetainInViewerOnExit: pane.shouldRetainInViewerOnExit,
                hasCheckpointFD: false,
                hasLegacyTsp: false,
                error: error.localizedDescription
            ), to: conn)
        }
    }

    private func handleSnapshotTspNext(snapshotID: UUID, from conn: Connection) {
        guard let iterator = legacyRestoreIterators[snapshotID],
              let next = iterator.next() else {
            legacyRestoreIterators.removeValue(forKey: snapshotID)
            sendEvent(.snapshotTspChunk(snapshotID: snapshotID, update: nil, done: true), to: conn)
            return
        }
        enqueuePending(.tspTransfer(
            target: .snapshot(snapshotID: snapshotID),
            updates: [next],
            updateIndex: 0,
            payloadOffset: 0,
            trailingEvent: nil
        ), to: conn)
    }

    private func enqueueLazyUpdates(
        _ updates: [MuxTspApplied],
        requestID: UUID,
        trailingEvent: MuxHolderEvent,
        to conn: Connection
    ) {
        if updates.isEmpty {
            sendEvent(trailingEvent, to: conn)
            return
        }
        enqueuePending(.tspTransfer(
            target: .lazy(requestID: requestID),
            updates: updates,
            updateIndex: 0,
            payloadOffset: 0,
            trailingEvent: trailingEvent
        ), to: conn)
    }

    private func handleTspLazyRestoreHeader(requestID: UUID, sentBlobIDs: [String], from conn: Connection) {
        guard let pane else {
            sendEvent(.tspLazyRestoreHeaderDone(
                requestID: requestID,
                chatSurfaceID: nil,
                chatIncarnation: nil,
                addedSentBlobIDs: [],
                capturedThroughSequence: lastTspUpdateSequence
            ), to: conn)
            return
        }
        let initial = Set(sentBlobIDs)
        var sent = initial
        let header = pane.tspLazyRestoreHeader(sentBlobIDs: &sent)
        let capturedSeq = lastTspUpdateSequence
        enqueueLazyUpdates(
            header.updates,
            requestID: requestID,
            trailingEvent: .tspLazyRestoreHeaderDone(
                requestID: requestID,
                chatSurfaceID: header.chatSurfaceID,
                chatIncarnation: header.chatIncarnation,
                addedSentBlobIDs: Array(sent.subtracting(initial)),
                capturedThroughSequence: capturedSeq
            ),
            to: conn
        )
    }

    private func handleTspLazyRestoreMainChild(
        requestID: UUID,
        surfaceID: String,
        incarnation: UInt64,
        childID: String,
        beforeID: String?,
        sentBlobIDs: [String],
        from conn: Connection
    ) {
        guard let pane else {
            sendEvent(.tspLazyRestoreMainChildDone(
                requestID: requestID,
                found: false,
                encodedBytes: 0,
                addedSentBlobIDs: [],
                capturedThroughSequence: lastTspUpdateSequence
            ), to: conn)
            return
        }
        let initial = Set(sentBlobIDs)
        var sent = initial
        let capturedSeq = lastTspUpdateSequence
        guard let child = pane.tspLazyRestoreMainChild(
            surfaceID: surfaceID,
            incarnation: incarnation,
            childID: childID,
            beforeID: beforeID,
            sentBlobIDs: &sent
        ) else {
            sendEvent(.tspLazyRestoreMainChildDone(
                requestID: requestID,
                found: false,
                encodedBytes: 0,
                addedSentBlobIDs: [],
                capturedThroughSequence: capturedSeq
            ), to: conn)
            return
        }
        enqueueLazyUpdates(
            child.updates,
            requestID: requestID,
            trailingEvent: .tspLazyRestoreMainChildDone(
                requestID: requestID,
                found: true,
                encodedBytes: child.encodedBytes,
                addedSentBlobIDs: Array(sent.subtracting(initial)),
                capturedThroughSequence: capturedSeq
            ),
            to: conn
        )
    }

    private func handleTspLazyBlobIfNeeded(
        requestID: UUID,
        blobID: String,
        loadedChatChildIDs: [String],
        sentBlobIDs: [String],
        from conn: Connection
    ) {
        guard let pane else {
            sendEvent(.tspLazyBlobUpdatesDone(requestID: requestID, addedSentBlobIDs: []), to: conn)
            return
        }
        let initial = Set(sentBlobIDs)
        var sent = initial
        let updates: [MuxTspApplied]
        if pane.tspClientNeedsBlob(blobID, loadedChatChildIDs: Set(loadedChatChildIDs)) {
            updates = pane.tspLazyBlobUpdates(for: [blobID], sentBlobIDs: &sent)
        } else {
            updates = []
        }
        enqueueLazyUpdates(
            updates,
            requestID: requestID,
            trailingEvent: .tspLazyBlobUpdatesDone(
                requestID: requestID,
                addedSentBlobIDs: Array(sent.subtracting(initial))
            ),
            to: conn
        )
    }

    private func handleTspLazyBlobUpdates(
        requestID: UUID,
        blobIDs: [String],
        sentBlobIDs: [String],
        from conn: Connection
    ) {
        guard let pane else {
            sendEvent(.tspLazyBlobUpdatesDone(requestID: requestID, addedSentBlobIDs: []), to: conn)
            return
        }
        let initial = Set(sentBlobIDs)
        var sent = initial
        let updates = pane.tspLazyBlobUpdates(for: Set(blobIDs), sentBlobIDs: &sent)
        enqueueLazyUpdates(
            updates,
            requestID: requestID,
            trailingEvent: .tspLazyBlobUpdatesDone(
                requestID: requestID,
                addedSentBlobIDs: Array(sent.subtracting(initial))
            ),
            to: conn
        )
    }

    private func installPaneCallbacks(_ pane: MuxPane) {
        pane.onDisplay = { [weak self] _, bytes in
            guard let self, let conn = self.activeConnection, let pane = self.pane else { return }
            self.pushStateDeltasIfChanged(pane)
            for chunk in MuxHolderFrameCodec.splitData(bytes) {
                if let frame = try? MuxHolderFrameCodec.encodeRaw(tag: .display, bytes: chunk) {
                    self.enqueue(frame, to: conn)
                }
            }
        }
        pane.onPtyOutput = { [weak self] _, bytes in
            guard let self, self.ptyOutputEnabled, let conn = self.activeConnection else { return }
            for chunk in MuxHolderFrameCodec.splitData(bytes) {
                if let frame = try? MuxHolderFrameCodec.encodeRaw(tag: .ptyOutput, bytes: chunk) {
                    self.enqueue(frame, to: conn)
                }
            }
        }
        pane.onPromptStart = { [weak self] _ in
            guard let self, let pane = self.pane else { return }
            self.pushStateDeltasIfChanged(pane)
            self.sendEventToActive(.promptStart)
        }
        pane.onNonEchoOutput = { [weak self] _, sequence in
            guard let self, let pane = self.pane else { return }
            self.pushStateDeltasIfChanged(pane)
            self.sendEventToActive(.nonEchoOutput(outputSequence: sequence))
        }
        pane.onTspAppliedWithDelivery = { [weak self] update, appliedKind in
            guard let self, let pane = self.pane else { return false }
            self.lastTspUpdateSequence = max(self.lastTspUpdateSequence, update.updateSequence)
            guard let conn = self.activeConnection else { return false }
            let transferID = UUID()
            let kind = MuxHolderTspKind(appliedKind)
            let hasTsp = pane.hasTspState
            let currentChatInfo = self.makeChatSurfaceInfo(pane)
            let chatChanged = currentChatInfo != self.lastReportedChatInfo
            if chatChanged {
                self.lastReportedChatInfo = currentChatInfo
            }
            self.enqueuePending(.tspTransfer(
                target: .live(
                    transferID: transferID,
                    kind: kind,
                    hasTspState: hasTsp,
                    chatSurfaceInfo: chatChanged ? currentChatInfo : nil,
                    clearChatSurface: (chatChanged && currentChatInfo == nil) ? true : nil
                ),
                updates: [update],
                updateIndex: 0,
                payloadOffset: 0,
                trailingEvent: nil
            ), to: conn)
            return self.activeConnection === conn && self.isVisible
        }
        pane.onClipboardRequest = { [weak self] request, payloads in
            guard let self, let pane = self.pane else { return }
            guard let conn = self.activeConnection else {
                // Deny outside libghostty-vt's parser callback so deferred state unwinds safely.
                self.queue.async { [weak pane] in
                    pane?.completeClipboard(requestID: request.id, response: MuxClipboardResponse(
                        requestID: request.id,
                        result: .denied,
                        contents: [],
                        available: [],
                        remember: false
                    ))
                }
                return
            }
            self.sendEvent(.clipboardRequest(request: request), to: conn)
            for (contentIndex, data) in payloads.enumerated() where !data.isEmpty {
                let chunks = MuxHolderFrameCodec.splitData(data)
                var offset = 0
                for (index, chunk) in chunks.enumerated() {
                    self.sendEvent(.clipboardRequestChunk(
                        requestID: request.id,
                        contentIndex: contentIndex,
                        offset: offset,
                        final: index == chunks.count - 1,
                        data: chunk
                    ), to: conn)
                    offset += chunk.count
                }
            }
        }
        pane.onNotification = { [weak self] _, title, body in
            self?.sendEventToActive(.notification(title: title, body: body))
        }
        pane.onOmpSessionFileChanged = { [weak self] _, sessionFile in
            self?.sendEventToActive(.stateUpdate(
                size: nil,
                metadata: nil,
                retainedTitle: nil,
                atPrompt: nil,
                awaitingOutputAfterInput: nil,
                outputSequence: nil,
                lastOutputAgeMs: nil,
                hasTspState: nil,
                tspChatSurfaceInfo: nil,
                clearChatSurface: nil,
                retainedMemoryBytes: nil,
                prePublishOverflowed: nil,
                ompSessionFile: sessionFile,
                clearOmpSessionFile: sessionFile == nil ? true : nil
            ))
        }
        pane.onNeedsResync = { [weak self] _ in
            self?.sendEventToActive(.needsResync)
        }
        pane.onExit = { [weak self] _, status in
            guard let self, let pane = self.pane else { return }
            self.sendEventToActive(.exited(status: status, keepOpen: pane.keepOpen))
        }
        pane.onRetainedCapacityRequest = { [weak pane] needed, protection in
            guard let pane else { return false }
            let current = pane.retainedMemoryUsage()
            if current <= MuxLimits.retainedBytes - needed { return true }
            let target = max(0, MuxLimits.retainedBytes - needed)
            _ = pane.reclaimRetainedState(toward: target, protection: protection)
            return pane.retainedMemoryUsage() <= MuxLimits.retainedBytes - needed
        }
        pane.onAvailableRetainedBytes = { [weak pane] in
            guard let pane else { return 0 }
            return max(0, MuxLimits.retainedBytes - pane.retainedMemoryUsage())
        }
    }

    private func makeChatSurfaceInfo(_ pane: MuxPane) -> MuxHolderChatSurfaceInfo? {
        guard let info = pane.tspChatSurfaceInfo else { return nil }
        return MuxHolderChatSurfaceInfo(
            surfaceID: info.surfaceID,
            incarnation: info.incarnation,
            mainChildIDs: info.mainChildIDs
        )
    }

    private func makeState(_ pane: MuxPane) -> MuxHolderPaneState {
        MuxHolderPaneState(
            paneID: pane.id,
            size: pane.size,
            keepOpen: pane.keepOpen,
            retainAfterExit: pane.retainAfterExit,
            published: pane.published,
            prePublishOverflowed: pane.prePublishOverflowed,
            metadata: pane.metadata,
            exitedStatus: pane.exitedStatus,
            retainedTitle: pane.retainedTitle,
            atPrompt: pane.atPrompt,
            awaitingOutputAfterInput: pane.awaitingOutputAfterInput,
            outputSequence: pane.outputSequence,
            lastOutputAgeMs: pane.lastOutputAgeMs,
            hasTspState: pane.hasTspState,
            tspChatSurfaceInfo: makeChatSurfaceInfo(pane),
            retainedMemoryBytes: pane.retainedMemoryUsage(),
            childPID: pane.childPID,
            ompSessionFile: pane.ompSessionFile
        )
    }

    private func recordBaselineState(_ pane: MuxPane) {
        lastReportedRetainedBytes = pane.retainedMemoryUsage()
        lastReportedTitle = pane.retainedTitle
        lastReportedAtPrompt = pane.atPrompt
        lastReportedAwaitingOutput = pane.awaitingOutputAfterInput
        lastReportedOutputSeq = pane.outputSequence
        lastReportedMetadata = pane.metadata
        lastReportedChatInfo = makeChatSurfaceInfo(pane)
    }

    private func pushStateDeltasIfChanged(_ pane: MuxPane) {
        guard let conn = activeConnection else { return }
        let titleChanged = pane.retainedTitle != lastReportedTitle
        let promptChanged = pane.atPrompt != lastReportedAtPrompt
        let awaitingChanged = pane.awaitingOutputAfterInput != lastReportedAwaitingOutput
        let seqChanged = pane.outputSequence != lastReportedOutputSeq
        let metaChanged = pane.metadata != lastReportedMetadata
        guard titleChanged || promptChanged || awaitingChanged || seqChanged || metaChanged else { return }

        if titleChanged { lastReportedTitle = pane.retainedTitle }
        if promptChanged { lastReportedAtPrompt = pane.atPrompt }
        if awaitingChanged { lastReportedAwaitingOutput = pane.awaitingOutputAfterInput }
        if seqChanged { lastReportedOutputSeq = pane.outputSequence }
        if metaChanged { lastReportedMetadata = pane.metadata }

        sendEvent(.stateUpdate(
            size: nil,
            metadata: metaChanged ? pane.metadata : nil,
            retainedTitle: titleChanged ? pane.retainedTitle : nil,
            atPrompt: promptChanged ? pane.atPrompt : nil,
            awaitingOutputAfterInput: awaitingChanged ? pane.awaitingOutputAfterInput : nil,
            outputSequence: seqChanged ? pane.outputSequence : nil,
            lastOutputAgeMs: seqChanged ? pane.lastOutputAgeMs : nil,
            hasTspState: nil,
            tspChatSurfaceInfo: nil,
            clearChatSurface: nil,
            retainedMemoryBytes: nil,
            prePublishOverflowed: pane.prePublishOverflowed ? true : nil
        ), to: conn)
    }

    private func beginTermination() {
        guard !terminating else { return }
        terminating = true
        unstagedTimer?.cancel(); unstagedTimer = nil
        retainedTimer?.cancel(); retainedTimer = nil
        acceptSource?.cancel(); acceptSource = nil
        listenFD = -1

        for conn in Array(pendingConnections.values) {
            closeConnection(conn)
        }
        if let active = activeConnection {
            closeConnection(active)
        }
        if let pane, pane.exitedStatus == nil {
            pane.onReaped = { [weak self] in self?.finishExit() }
            pane.terminate()
        } else if !stagingInFlight {
            finishExit()
        }
    }

    private func unlinkOwnedSocket() {
        guard boundSocketIno != 0 else { return }
        var st = stat()
        if lstat(socketPath, &st) == 0,
           st.st_dev == boundSocketDev,
           st.st_ino == boundSocketIno {
            _ = unlink(socketPath)
        }
        boundSocketDev = 0
        boundSocketIno = 0
    }

    private func finishExit() {
        guard !finished else { return }
        finished = true
        unlinkOwnedSocket()
        stopped.signal()
    }
}
