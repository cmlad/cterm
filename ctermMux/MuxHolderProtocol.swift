#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

nonisolated enum MuxHolderProtocolVersion {
    static let current = 1
    static let minSupported = 1

    static func negotiate(
        coordinatorCurrent: Int,
        coordinatorMin: Int,
        holderCurrent: Int = current,
        holderMin: Int = minSupported
    ) -> Int? {
        let negotiated = min(coordinatorCurrent, holderCurrent)
        let floor = max(coordinatorMin, holderMin)
        return negotiated >= floor ? negotiated : nil
    }
}

nonisolated enum MuxHolderFrameTag: UInt8, Sendable {
    case control = 1
    case display = 2
    case ptyOutput = 3
    case input = 4
    case inputQueued = 5
    case interrupt = 6
}

nonisolated struct MuxHolderChatSurfaceInfo: Codable, Equatable, Sendable {
    let surfaceID: String
    let incarnation: UInt64
    let mainChildIDs: [String]
}

nonisolated struct MuxHolderPaneState: Codable, Equatable, Sendable {
    let paneID: MuxPaneID
    var size: MuxPaneSize
    let keepOpen: Bool
    let retainAfterExit: Bool
    var published: Bool
    var prePublishOverflowed: Bool
    var metadata: MuxProcessMetadata
    var exitedStatus: Int32?
    var retainedTitle: String
    var atPrompt: Bool
    var awaitingOutputAfterInput: Bool
    var outputSequence: UInt64
    var lastOutputAgeMs: Int
    var hasTspState: Bool
    var tspChatSurfaceInfo: MuxHolderChatSurfaceInfo?
    var retainedMemoryBytes: Int
    var childPID: pid_t?

    var shouldRetainInViewerOnExit: Bool { keepOpen || retainAfterExit }
}

nonisolated struct MuxHolderTspMove: Codable, Equatable, Sendable {
    let nodeID: String
    let sourceMainChildID: String?
    let destinationMainChildID: String?
    let destinationParentID: String
    let destinationBeforeID: String?

    init(_ summary: TspMoveSummary) {
        self.nodeID = summary.nodeID
        self.sourceMainChildID = summary.sourceMainChildID
        self.destinationMainChildID = summary.destinationMainChildID
        self.destinationParentID = summary.destinationParentID
        self.destinationBeforeID = summary.destinationBeforeID
    }

    var asSummary: TspMoveSummary {
        TspMoveSummary(
            nodeID: nodeID,
            sourceMainChildID: sourceMainChildID,
            destinationMainChildID: destinationMainChildID,
            destinationParentID: destinationParentID,
            destinationBeforeID: destinationBeforeID
        )
    }
}

nonisolated struct MuxHolderTspAddedChild: Codable, Equatable, Sendable {
    let id: String
    let beforeID: String?

    init(_ child: TspAddedMainChild) {
        self.id = child.id
        self.beforeID = child.beforeID
    }

    var asAddedMainChild: TspAddedMainChild {
        TspAddedMainChild(id: id, beforeID: beforeID)
    }
}

nonisolated enum MuxHolderTspKind: Codable, Equatable, Sendable {
    case other
    case blob(id: String)
    case open(chat: Bool)
    case frame(
        referencedBlobIDs: [String],
        moves: [MuxHolderTspMove],
        navigationTargets: [String],
        addedMainChildren: [MuxHolderTspAddedChild]
    )

    init(_ kind: TspAppliedKind) {
        switch kind {
        case .other:
            self = .other
        case .blob(let id):
            self = .blob(id: id)
        case .open(let chat):
            self = .open(chat: chat)
        case .frame(let referencedBlobIDs, let moves, let navigationTargets, let addedMainChildren):
            self = .frame(
                referencedBlobIDs: Array(referencedBlobIDs),
                moves: moves.map(MuxHolderTspMove.init),
                navigationTargets: navigationTargets,
                addedMainChildren: addedMainChildren.map(MuxHolderTspAddedChild.init)
            )
        }
    }

    var asAppliedKind: TspAppliedKind {
        switch self {
        case .other:
            return .other
        case .blob(let id):
            return .blob(id: id)
        case .open(let chat):
            return .open(chat: chat)
        case .frame(let referencedBlobIDs, let moves, let navigationTargets, let addedMainChildren):
            return .frame(
                referencedBlobIDs: Set(referencedBlobIDs),
                moves: moves.map(\.asSummary),
                navigationTargets: navigationTargets,
                addedMainChildren: addedMainChildren.map(\.asAddedMainChild)
            )
        }
    }
}

nonisolated struct MuxHolderStageRequest: Codable, Equatable, Sendable {
    let paneID: MuxPaneID
    let endpointPath: String
    let workspaceInstance: UUID?
    let launch: MuxPaneLaunch
    let inheritedWorkingDirectory: String?
    let programVersion: String
    let muxSocketPath: String?
    let capturePrePublish: Bool
    let retainAfterExit: Bool
}

nonisolated enum MuxHolderCommand: Codable, Sendable {
    case hello(protocolVersion: Int, minVersion: Int, endpointPath: String)
    case stage(MuxHolderStageRequest)
    case publish(requestID: UUID, replayPrePublish: Bool)
    case resize(MuxPaneSize)
    case setFocus(Bool)
    case setVisibility(Bool)
    case setPtyOutputEnabled(Bool)
    case clear(MuxClearKind)
    case tspInteraction(MuxTspInteraction, queued: Bool)
    case tspRendered(MuxTspRendered)
    case clipboardChunk(MuxClipboardChunk)
    case clipboardResponse(MuxClipboardResponse)
    case denyClipboardRequests
    case refreshMetadata
    case reclaimRetained(toward: Int)
    case terminate

    // Request/response RPCs
    case controlSend(requestID: UUID, data: Data)
    case readScreen(requestID: UUID, format: MuxScreenFormat, scrollback: Bool, lines: Int?)
    case controlSubscribeBoundary(requestID: UUID, includeScreen: Bool)
    case requestSnapshot(snapshotID: UUID, includeLegacyTsp: Bool)
    case snapshotTspNext(snapshotID: UUID)
    case snapshotTspCancel(snapshotID: UUID)
    case tspLazyRestoreHeader(requestID: UUID, sentBlobIDs: [String])
    case tspLazyRestoreMainChild(
        requestID: UUID,
        surfaceID: String,
        incarnation: UInt64,
        childID: String,
        beforeID: String?,
        sentBlobIDs: [String]
    )
    case tspLazyBlobIfNeeded(
        requestID: UUID,
        blobID: String,
        loadedChatChildIDs: [String],
        sentBlobIDs: [String]
    )
    case tspLazyBlobUpdates(requestID: UUID, blobIDs: [String], sentBlobIDs: [String])
    case tspTopLevelMainChildID(requestID: UUID, surfaceID: String, incarnation: UInt64, nodeID: String)
    case tspSearchUnloaded(
        requestID: UUID,
        surfaceID: String,
        incarnation: UInt64,
        childIDs: [String],
        query: String
    )
}

nonisolated enum MuxHolderEvent: Codable, Sendable {
    case helloAck(
        protocolVersion: Int,
        paneID: MuxPaneID?,
        endpointPath: String?,
        workspaceInstance: UUID?,
        staged: Bool,
        state: MuxHolderPaneState?,
        build: String
    )
    case helloRejected(reason: String)
    case stageResult(ok: Bool, error: String?, state: MuxHolderPaneState?)
    case prePublishChunk(requestID: UUID, offset: Int, final: Bool, data: Data)
    case publishAck(requestID: UUID)
    case inputRejected(originatorID: UInt64, reason: String)
    case stateUpdate(
        size: MuxPaneSize?,
        metadata: MuxProcessMetadata?,
        retainedTitle: String?,
        atPrompt: Bool?,
        awaitingOutputAfterInput: Bool?,
        outputSequence: UInt64?,
        lastOutputAgeMs: Int?,
        hasTspState: Bool?,
        tspChatSurfaceInfo: MuxHolderChatSurfaceInfo?,
        clearChatSurface: Bool?,
        retainedMemoryBytes: Int?,
        prePublishOverflowed: Bool?
    )
    case promptStart
    case nonEchoOutput(outputSequence: UInt64)
    case notification(title: String, body: String)
    case needsResync
    case exited(status: Int32, keepOpen: Bool)

    // Chunked clipboard requests from holder -> coordinator
    case clipboardRequest(request: MuxClipboardRequest)
    case clipboardRequestChunk(requestID: UUID, contentIndex: Int, offset: Int, final: Bool, data: Data)

    // Live TSP applied updates (chunked using MuxTspApplied.offset/final at holderChunkBytes)
    case tspAppliedChunk(
        transferID: UUID,
        update: MuxTspApplied,
        kind: MuxHolderTspKind?,
        hasTspState: Bool?,
        chatSurfaceInfo: MuxHolderChatSurfaceInfo?,
        clearChatSurface: Bool?
    )

    // Snapshot handoff (with SCM_RIGHTS checkpoint FD attached to snapshotBoundary when hasCheckpointFD == true)
    case snapshotBoundary(
        snapshotID: UUID,
        size: MuxPaneSize,
        metadata: MuxProcessMetadata,
        exitStatus: Int32?,
        shouldRetainInViewerOnExit: Bool,
        hasCheckpointFD: Bool,
        hasLegacyTsp: Bool,
        error: String?
    )
    case snapshotTspChunk(snapshotID: UUID, update: MuxTspApplied?, done: Bool)

    // Control plane RPC responses
    case screenChunk(requestID: UUID, offset: Int, final: Bool, data: Data)
    case controlSubscribeBoundaryResult(requestID: UUID, state: MuxHolderPaneState, hasScreen: Bool)
    case readScreenResult(
        requestID: UUID,
        rows: UInt16?,
        columns: UInt16?,
        scrollbackRows: Int?,
        exitedStatus: Int32?,
        errorCode: String?,
        errorMessage: String?
    )
    case controlSendResult(requestID: UUID, status: String, outputSequence: UInt64?)

    // Lazy TSP RPC responses (chunked at holderChunkBytes)
    case tspLazyTransferChunk(requestID: UUID, update: MuxTspApplied)
    case tspLazyRestoreHeaderDone(
        requestID: UUID,
        chatSurfaceID: String?,
        chatIncarnation: UInt64?,
        addedSentBlobIDs: [String],
        capturedThroughSequence: UInt64?
    )
    case tspLazyRestoreMainChildDone(
        requestID: UUID,
        found: Bool,
        encodedBytes: Int,
        addedSentBlobIDs: [String],
        capturedThroughSequence: UInt64?
    )
    case tspLazyBlobUpdatesDone(requestID: UUID, addedSentBlobIDs: [String])
    case tspTopLevelMainChildIDResult(requestID: UUID, childID: String?)
    case tspSearchUnloadedResult(requestID: UUID, total: Int, hits: [MuxTspSearchHit])
}

nonisolated enum MuxHolderFrameCodec {
    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()

    static func encodeCommand(_ command: MuxHolderCommand) throws -> Data {
        try MuxFrameEncoder.encode(
            tag: MuxHolderFrameTag.control.rawValue,
            payload: encoder.encode(command)
        )
    }

    static func decodeCommand(_ payload: Data) throws -> MuxHolderCommand {
        do { return try decoder.decode(MuxHolderCommand.self, from: payload) }
        catch { throw MuxProtocolError.malformedMessage(error.localizedDescription) }
    }

    static func encodeEvent(_ event: MuxHolderEvent) throws -> Data {
        try MuxFrameEncoder.encode(
            tag: MuxHolderFrameTag.control.rawValue,
            payload: encoder.encode(event)
        )
    }

    static func decodeEvent(_ payload: Data) throws -> MuxHolderEvent {
        do { return try decoder.decode(MuxHolderEvent.self, from: payload) }
        catch { throw MuxProtocolError.malformedMessage(error.localizedDescription) }
    }

    static func encodeInput(originatorID: UInt64, bytes: Data) throws -> Data {
        var payload = Data(capacity: 8 + bytes.count)
        var bigID = originatorID.bigEndian
        withUnsafeBytes(of: &bigID) { payload.append(contentsOf: $0) }
        payload.append(bytes)
        return try MuxFrameEncoder.encode(tag: MuxHolderFrameTag.input.rawValue, payload: payload)
    }

    static func decodeInput(_ payload: Data) throws -> (originatorID: UInt64, bytes: Data) {
        guard payload.count >= 8 else {
            throw MuxProtocolError.malformedFrame("holder input frame is truncated")
        }
        let originatorID = payload.prefix(8).withUnsafeBytes {
            UInt64(bigEndian: $0.loadUnaligned(as: UInt64.self))
        }
        return (originatorID, Data(payload.dropFirst(8)))
    }

    static func encodeRaw(tag: MuxHolderFrameTag, bytes: Data) throws -> Data {
        try MuxFrameEncoder.encode(tag: tag.rawValue, payload: bytes)
    }

    static func splitData(_ data: Data, chunkSize: Int = MuxLimits.holderChunkBytes) -> [Data] {
        guard !data.isEmpty else { return [] }
        let step = max(1, chunkSize)
        if data.count <= step { return [data] }
        var chunks: [Data] = []
        chunks.reserveCapacity((data.count + step - 1) / step)
        var offset = 0
        while offset < data.count {
            let end = min(data.count, offset + step)
            chunks.append(data.subdata(in: offset..<end))
            offset = end
        }
        return chunks
    }

    static func chunkTspApplied(
        _ update: MuxTspApplied,
        chunkSize: Int = MuxLimits.holderChunkBytes
    ) -> [MuxTspApplied] {
        let step = max(1, chunkSize)
        if update.payload.count <= step {
            var single = update
            single.offset = 0
            single.final = true
            return [single]
        }
        var result: [MuxTspApplied] = []
        result.reserveCapacity((update.payload.count + step - 1) / step)
        var offset = 0
        while offset < update.payload.count {
            let end = min(update.payload.count, offset + step)
            let isFinal = end == update.payload.count
            result.append(MuxTspApplied(
                paneID: update.paneID,
                surfaceID: update.surfaceID,
                incarnation: update.incarnation,
                producerSequence: update.producerSequence,
                updateSequence: update.updateSequence,
                offset: offset,
                final: isFinal,
                transient: update.transient,
                payload: update.payload.subdata(in: offset..<end),
                reset: offset == 0 ? update.reset : false,
                removedBlobIDs: isFinal ? update.removedBlobIDs : [],
                lazyHeader: offset == 0 ? update.lazyHeader : nil
            ))
            offset = end
        }
        return result
    }
}

nonisolated struct MuxHolderPaths: Equatable, Sendable {
    enum PathError: LocalizedError {
        case invalidDirectory(String)

        var errorDescription: String? {
            switch self {
            case .invalidDirectory(let message): message
            }
        }
    }

    let canonicalEndpointPath: String
    let directory: String

    init(endpointPath: String) {
        let canonical = (endpointPath as NSString).standardizingPath
        self.canonicalEndpointPath = canonical
        let preferred = canonical + ".h"
        let sample = preferred + "/" + String(repeating: "x", count: 22) + ".s"
        if (try? MuxEndpoint.validateSocketPath(sample)) != nil {
            self.directory = preferred
        } else {
            let digest = SHA256.hash(data: Data(canonical.utf8))
            let prefix = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
            self.directory = "/tmp/cterm-\(getuid())-\(prefix)"
        }
    }

    func ensureDirectory() throws {
        try FileManager.default.createDirectory(
            atPath: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var st = stat()
        guard lstat(directory, &st) == 0 else {
            throw PathError.invalidDirectory("could not stat holder directory: \(String(cString: strerror(errno)))")
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw PathError.invalidDirectory("holder directory path is not a real directory: \(directory)")
        }
        guard st.st_uid == getuid() else {
            throw PathError.invalidDirectory("holder directory is not owned by current user: \(directory)")
        }
        if (st.st_mode & 0o077) != 0 {
            _ = chmod(directory, 0o700)
            guard lstat(directory, &st) == 0, (st.st_mode & 0o077) == 0 else {
                throw PathError.invalidDirectory("holder directory permissions are too broad: \(directory)")
            }
        }
    }

    static func encodePaneID(_ paneID: MuxPaneID) -> String {
        let uuid = paneID.rawValue.uuid
        let bytes = withUnsafeBytes(of: uuid) { Data($0) }
        let encoded = bytes.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return encoded + ".s"
    }

    static func decodePaneID(_ filename: String) -> MuxPaneID? {
        guard filename.hasSuffix(".s") else { return nil }
        let stem = String(filename.dropLast(2))
        guard stem.count == 22 else { return nil }
        let base64 = stem
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/") + "=="
        guard let data = Data(base64Encoded: base64), data.count == 16 else { return nil }
        let tuple: uuid_t = data.withUnsafeBytes { raw in
            let b = raw.bindMemory(to: UInt8.self)
            return (
                b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]
            )
        }
        return MuxPaneID(rawValue: UUID(uuid: tuple))
    }

    func socketPath(for paneID: MuxPaneID) throws -> String {
        let path = (directory as NSString).appendingPathComponent(Self.encodePaneID(paneID))
        try MuxEndpoint.validateSocketPath(path)
        return path
    }
}

nonisolated struct MuxCoordinatorState: Codable, Equatable, Sendable {
    static let currentVersion = 1

    enum LoadResult: Equatable, Sendable {
        case missing
        case loaded(MuxCoordinatorState)
    }

    enum StateError: LocalizedError {
        case io(String)
        case corrupt(String)

        var errorDescription: String? {
            switch self {
            case .io(let message), .corrupt(let message): message
            }
        }
    }

    let version: Int
    let endpointPath: String
    let workspaceInstance: UUID
    let manifest: MuxWorkspaceManifest
    let manifestRevision: UInt64
    let activeLegacyToken: UUID?
    let acceptedMultiClientTokens: [UUID]

    init(
        endpointPath: String,
        workspaceInstance: UUID,
        manifest: MuxWorkspaceManifest,
        manifestRevision: UInt64,
        activeLegacyToken: UUID?,
        acceptedMultiClientTokens: [UUID]
    ) {
        self.version = Self.currentVersion
        self.endpointPath = (endpointPath as NSString).standardizingPath
        self.workspaceInstance = workspaceInstance
        self.manifest = manifest
        self.manifestRevision = manifestRevision
        self.activeLegacyToken = activeLegacyToken
        self.acceptedMultiClientTokens = acceptedMultiClientTokens
    }

    static func load(from path: String, expectedEndpointPath: String) throws -> LoadResult {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return .missing }
            throw StateError.io("could not open coordinator state \(path): \(String(cString: strerror(errno)))")
        }
        defer { close(fd) }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n > 0 {
                data.append(buffer, count: n)
                if data.count > MuxLimits.frameBytes {
                    throw StateError.corrupt("coordinator state file exceeds size limit")
                }
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw StateError.io("could not read coordinator state \(path): \(String(cString: strerror(errno)))")
            }
        }

        let state: MuxCoordinatorState
        do {
            state = try JSONDecoder().decode(MuxCoordinatorState.self, from: data)
        } catch {
            throw StateError.corrupt("could not decode coordinator state: \(error.localizedDescription)")
        }

        guard state.version == Self.currentVersion else {
            throw StateError.corrupt("unsupported coordinator state version \(state.version)")
        }
        let canonicalExpected = (expectedEndpointPath as NSString).standardizingPath
        guard state.endpointPath == canonicalExpected else {
            throw StateError.corrupt(
                "coordinator state endpoint mismatch: expected \(canonicalExpected), got \(state.endpointPath)"
            )
        }
        do {
            _ = try MuxManifestValidator.validate(state.manifest)
        } catch {
            throw StateError.corrupt("coordinator state manifest is invalid: \(error.localizedDescription)")
        }
        return .loaded(state)
    }

    func saveAtomically(to path: String) throws {
        let encoded: Data
        do {
            encoded = try JSONEncoder().encode(self)
        } catch {
            throw StateError.io("could not encode coordinator state: \(error.localizedDescription)")
        }

        let tmpPath = "\(path).tmp.\(getpid()).\(UUID().uuidString)"
        let fd = open(tmpPath, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw StateError.io("could not create temporary state file: \(String(cString: strerror(errno)))")
        }

        var writeError: Int32 = 0
        encoded.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = write(fd, base.advanced(by: offset), raw.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0, errno == EINTR {
                    continue
                } else {
                    writeError = errno
                    break
                }
            }
        }

        let closeResult = close(fd)
        if writeError != 0 {
            unlink(tmpPath)
            throw StateError.io("could not write coordinator state: \(String(cString: strerror(writeError)))")
        }
        if closeResult != 0 {
            let err = errno
            unlink(tmpPath)
            throw StateError.io("could not close coordinator state: \(String(cString: strerror(err)))")
        }
        if rename(tmpPath, path) != 0 {
            let err = errno
            unlink(tmpPath)
            throw StateError.io("could not commit coordinator state: \(String(cString: strerror(err)))")
        }
    }
}
