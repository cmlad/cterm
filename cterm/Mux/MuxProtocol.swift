#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

nonisolated enum MuxProtocolVersion {
    static let major = 1
    /// `cterm-mux <major>.<build>`. `Scripts/ship.sh` bumps the build whenever cterm-mux sources
    /// change: connecting installs the new binary on remote hosts, and a remote server still running
    /// an older build shows `*`.
    static let daemonBuildTag = "cterm-mux 1.19"

    /// Parses `"cterm-mux <major>.<build>"` into `(major, build)`.
    static func parseBuildTag(_ tag: String?) -> (major: Int, build: Int)? {
        guard let tag else { return nil }
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "cterm-mux "
        guard trimmed.hasPrefix(prefix) else { return nil }
        let parts = trimmed.dropFirst(prefix.count).split(separator: ".", maxSplits: 2)
        guard parts.count == 2,
              let major = Int(parts[0]),
              let build = Int(parts[1]) else {
            return nil
        }
        return (major, build)
    }

    /// Returns `true` when `remoteBuild` is older than `localBuild` (or missing/unparseable).
    /// A remote running a *newer* build than the currently running cTerm process (e.g. after
    /// `/Applications/cTerm.app` was replaced on disk without relaunching) is not outdated.
    static func isBuildOutdated(_ remoteBuild: String?, comparedTo localBuild: String = daemonBuildTag) -> Bool {
        guard let remote = parseBuildTag(remoteBuild) else { return true }
        guard let local = parseBuildTag(localBuild) else { return remoteBuild != localBuild }
        return remote < local
    }
}

nonisolated enum MuxCapability {
    static let control = "control"
    static let workspaceSync = "workspaceSync"
    static let multiClient = "multiClient"
    static let clipboard = "clipboard"
    static let queuedInput = "queuedInput"
    static let tspWindow = "tspWindow"
    static let ompFork = "ompFork"
    static let fileTransfer = "fileTransfer"
}

nonisolated enum MuxLimits {
    static let retainedBytes = 256 * 1024 * 1024
    static let frameBytes = 4 * 1024 * 1024
    static let dataChunkBytes = 1024 * 1024
    static let fileChunkBytes = 512 * 1024
    static let fileWindowBytes = 2 * 1024 * 1024
    static let screenReadBytes = 1024 * 1024
    static let tspMessageBytes = 24 * 1024 * 1024
    static let serverQueueBytes = 8 * 1024 * 1024
    static let clientQueueBytes = 16 * 1024 * 1024
    static let holderOutboundQueueBytes = 8 * 1024 * 1024
    static let holderChunkBytes = dataChunkBytes / 2
    static let paneWriteQueueBytes = 1024 * 1024
    // User input cannot consume the final 64 KiB, preserving headroom for
    // parser, device, and TSP replies even when a child stops reading.
    static let paneReplyReserveBytes = 64 * 1024
    static let paneInputQueueBytes = paneWriteQueueBytes - paneReplyReserveBytes
}

nonisolated enum MuxPaneWriteSource: Sendable {
    case input
    case terminalReply
}

nonisolated enum MuxPaneWriteAdmission {
    static func accepts(
        pendingBytes: Int,
        incomingBytes: Int,
        source: MuxPaneWriteSource
    ) -> Bool {
        guard pendingBytes >= 0, incomingBytes >= 0 else { return false }
        let limit = source == .input
            ? MuxLimits.paneInputQueueBytes
            : MuxLimits.paneWriteQueueBytes
        return incomingBytes <= limit && pendingBytes <= limit - incomingBytes
    }
}

nonisolated enum MuxRetention {
    static func primaryScrollbackLimit(
        primaryResidentBytes: Int,
        totalRetainedBytes: Int,
        targetRetainedBytes: Int
    ) -> Int {
        let reclaim = max(0, totalRetainedBytes - targetRetainedBytes)
        return max(0, primaryResidentBytes - reclaim)
    }
}

/// Accounts only live events waiting behind the active transfer. The active
/// retained-state transfer may legitimately exceed the socket queue limit and
/// is streamed in bounded frames.
nonisolated struct MuxLiveTransferBudget: Sendable {
    private let limit: Int
    private(set) var activeBytes: Int?
    private var waiting: [Int] = []
    private(set) var waitingBytes = 0

    init(limit: Int = MuxLimits.serverQueueBytes) {
        self.limit = limit
    }

    mutating func enqueue(bytes: Int, occupiedBytes: Int = 0) -> Bool {
        guard bytes >= 0, occupiedBytes >= 0 else { return false }
        if activeBytes == nil {
            activeBytes = bytes
            return true
        }
        let occupied = min(limit, occupiedBytes)
        guard waitingBytes <= limit - occupied,
              bytes <= limit - occupied - waitingBytes else { return false }
        waiting.append(bytes)
        waitingBytes += bytes
        return true
    }

    mutating func completeActive() {
        guard activeBytes != nil else { return }
        if waiting.isEmpty {
            activeBytes = nil
            return
        }
        let promoted = waiting.removeFirst()
        waitingBytes -= promoted
        activeBytes = promoted
    }

    mutating func rebuild(bytesList: [Int]) {
        guard let first = bytesList.first else {
            activeBytes = nil
            waiting.removeAll(keepingCapacity: false)
            waitingBytes = 0
            return
        }
        activeBytes = first
        waiting = Array(bytesList.dropFirst())
        waitingBytes = waiting.reduce(0, +)
    }
}

nonisolated struct MuxEndpoint: Equatable, Sendable {
    let socketPath: String
    let isDefault: Bool
    var path: String { socketPath }
    var parentDirectory: String { (socketPath as NSString).deletingLastPathComponent }
    var lockPath: String { socketPath + ".lock" }
    var statePath: String { socketPath + ".state.json" }

    private static var defaultHomeDirectory: String {
        #if os(iOS)
        NSHomeDirectory()
        #else
        FileManager.default.homeDirectoryForCurrentUser.path
        #endif
    }

    static func resolve(
        arguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = MuxEndpoint.defaultHomeDirectory
    ) throws -> MuxEndpoint {
        var argumentPath: String?
        var index = 1
        while index < arguments.count {
            if arguments[index] == "--mux-socket" {
                guard index + 1 < arguments.count, !arguments[index + 1].isEmpty else {
                    throw MuxProtocolError.invalidEndpoint("--mux-socket requires a path")
                }
                argumentPath = arguments[index + 1]
                index += 2
            } else {
                index += 1
            }
        }
        if let argumentPath {
            try validateSocketPath(argumentPath)
            return MuxEndpoint(socketPath: argumentPath, isDefault: false)
        }
        if let environmentPath = environment["CTERM_MUX_SOCKET"], !environmentPath.isEmpty {
            try validateSocketPath(environmentPath)
            return MuxEndpoint(socketPath: environmentPath, isDefault: false)
        }
        let path = defaultSocketPath(environment: environment, homeDirectory: homeDirectory)
        try validateSocketPath(path)
        return MuxEndpoint(socketPath: path, isDefault: true)
    }

    private static func defaultSocketPath(
        environment: [String: String],
        homeDirectory: String
    ) -> String {
        #if os(Linux)
        if let runtimeDir = environment["XDG_RUNTIME_DIR"], !runtimeDir.isEmpty {
            let candidate = (runtimeDir as NSString).appendingPathComponent("cterm/mux-v1.sock")
            if candidate.utf8.count < 104 { return candidate }
        }
        let stateCandidate = (homeDirectory as NSString)
            .appendingPathComponent(".local/state/cterm/mux-v1.sock")
        if stateCandidate.utf8.count < 104 { return stateCandidate }
        return "/tmp/cterm-\(getuid())/mux-v1.sock"
        #elseif CTERM_DEV
        // Debug builds run their own daemon so development never touches the daily one.
        return (homeDirectory as NSString)
            .appendingPathComponent("Library/Application Support/cterm-dev/mux-v1.sock")
        #else
        return (homeDirectory as NSString)
            .appendingPathComponent("Library/Application Support/cterm/mux-v1.sock")
        #endif
    }

    static func validateSocketPath(_ path: String) throws {
        guard path.utf8.count < 104 else {
            throw MuxProtocolError.invalidEndpoint("Unix socket path is too long")
        }
        guard path.hasPrefix("/") else {
            throw MuxProtocolError.invalidEndpoint("Unix socket path must be absolute")
        }
    }
}

nonisolated protocol MuxIdentifier: RawRepresentable, Codable, Hashable, Sendable where RawValue == UUID {
    init(rawValue: UUID)
}

nonisolated extension MuxIdentifier {
    init() { self.init(rawValue: UUID()) }

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        guard let uuid = UUID(uuidString: value) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "invalid UUID"))
        }
        self.init(rawValue: uuid)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue.uuidString)
    }
}

nonisolated struct MuxWindowID: MuxIdentifier { let rawValue: UUID; init(rawValue: UUID) { self.rawValue = rawValue } }
nonisolated struct MuxTabID: MuxIdentifier { let rawValue: UUID; init(rawValue: UUID) { self.rawValue = rawValue } }
nonisolated struct MuxPaneID: MuxIdentifier { let rawValue: UUID; init(rawValue: UUID) { self.rawValue = rawValue } }

nonisolated extension MuxPaneID {
    var ompPaneNumber: Int {
        let prefix = rawValue.uuidString.prefix(8)
        let value = UInt32(prefix, radix: 16) ?? 1
        return Int(max(1, value & 0x7fff_ffff))
    }
}

nonisolated struct MuxClipboardPromptQueue: Sendable {
    private struct Entry: Equatable, Sendable {
        let requestID: UUID
        let paneID: MuxPaneID
    }

    private var waiting: [Entry] = []
    private var active: Entry?

    mutating func enqueue(requestID: UUID, paneID: MuxPaneID) {
        guard active?.requestID != requestID,
              !waiting.contains(where: { $0.requestID == requestID }) else { return }
        waiting.append(Entry(requestID: requestID, paneID: paneID))
    }

    mutating func beginNext() -> UUID? {
        guard active == nil, !waiting.isEmpty else { return nil }
        active = waiting.removeFirst()
        return active?.requestID
    }

    mutating func complete(requestID: UUID) {
        if active?.requestID == requestID { active = nil }
    }

    mutating func cancel(paneID: MuxPaneID? = nil) {
        if let active, paneID == nil || active.paneID == paneID {
            self.active = nil
        }
        waiting.removeAll { entry in
            paneID == nil || entry.paneID == paneID
        }
    }
}

nonisolated enum MuxSplitAxis: String, Codable, Sendable {
    case sideBySide
    case stacked
}

nonisolated indirect enum MuxPaneNode: Codable, Equatable, Sendable {
    case pane(MuxPaneID)
    case split(axis: MuxSplitAxis, firstFraction: Double, first: MuxPaneNode, second: MuxPaneNode)

    private enum CodingKeys: String, CodingKey { case kind, pane, axis, firstFraction, first, second }
    private enum Kind: String, Codable { case pane, split }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .pane:
            self = .pane(try c.decode(MuxPaneID.self, forKey: .pane))
        case .split:
            self = .split(
                axis: try c.decode(MuxSplitAxis.self, forKey: .axis),
                firstFraction: try c.decode(Double.self, forKey: .firstFraction),
                first: try c.decode(MuxPaneNode.self, forKey: .first),
                second: try c.decode(MuxPaneNode.self, forKey: .second)
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .pane(let id):
            try c.encode(Kind.pane, forKey: .kind)
            try c.encode(id, forKey: .pane)
        case .split(let axis, let fraction, let first, let second):
            try c.encode(Kind.split, forKey: .kind)
            try c.encode(axis, forKey: .axis)
            try c.encode(min(1, max(0, fraction)), forKey: .firstFraction)
            try c.encode(first, forKey: .first)
            try c.encode(second, forKey: .second)
        }
    }

    var paneIDs: [MuxPaneID] {
        switch self {
        case .pane(let id): [id]
        case .split(_, _, let first, let second): first.paneIDs + second.paneIDs
        }
    }

    func replacing(_ paneID: MuxPaneID, with replacement: MuxPaneNode) -> MuxPaneNode {
        switch self {
        case .pane(let id): id == paneID ? replacement : self
        case .split(let axis, let fraction, let first, let second):
            .split(
                axis: axis,
                firstFraction: fraction,
                first: first.replacing(paneID, with: replacement),
                second: second.replacing(paneID, with: replacement)
            )
        }
    }

    func hasSameTopology(as other: MuxPaneNode) -> Bool {
        switch (self, other) {
        case (.pane(let lhs), .pane(let rhs)):
            return lhs == rhs
        case (.split(let a1, _, let f1, let s1), .split(let a2, _, let f2, let s2)):
            return a1 == a2 && f1.hasSameTopology(as: f2) && s1.hasSameTopology(as: s2)
        default:
            return false
        }
    }

    func removing(_ paneID: MuxPaneID) -> MuxPaneNode? {
        switch self {
        case .pane(let id): return id == paneID ? nil : self
        case .split(let axis, let fraction, let first, let second):
            let a = first.removing(paneID)
            let b = second.removing(paneID)
            switch (a, b) {
            case (nil, nil): return nil
            case (let survivor?, nil), (nil, let survivor?): return survivor
            case (let a?, let b?): return .split(axis: axis, firstFraction: fraction, first: a, second: b)
            }
        }
    }
}

nonisolated struct MuxRect: Codable, Equatable, Sendable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
}

nonisolated struct MuxPaneSize: Codable, Equatable, Sendable {
    var rows: UInt16
    var columns: UInt16
    var cellWidthPixels: UInt16
    var cellHeightPixels: UInt16
    var cellWidthPoints: Double
    var cellHeightPoints: Double

    static let initial = MuxPaneSize(
        rows: 24, columns: 80,
        cellWidthPixels: 8, cellHeightPixels: 16,
        cellWidthPoints: 8, cellHeightPoints: 16
    )
}

nonisolated struct MuxProcessMetadata: Codable, Equatable, Sendable {
    var foregroundPID: Int32?
    var executableBasename: String?
    var workingDirectory: String?
    var echoEnabled: Bool
}

nonisolated enum MuxClipboardLocation: Int32, Codable, Sendable {
    case standard = 0
    case selection = 1
    case primary = 2
}

nonisolated enum MuxClipboardKind: String, Codable, Sendable {
    case read
    case write
}

nonisolated enum MuxClipboardResult: String, Codable, Sendable {
    case success
    case denied
    case unsupported
    case busy
    case invalidData
    case ioError
}

nonisolated struct MuxClipboardContentDescriptor: Codable, Equatable, Sendable {
    var mime: String
    var byteCount: Int
}

nonisolated struct MuxClipboardRequest: Codable, Equatable, Sendable {
    var id: UUID
    var paneID: MuxPaneID
    var token: UInt64
    var kind: MuxClipboardKind
    var location: MuxClipboardLocation
    var name: String
    var granted: Bool
    var canRemember: Bool
    var mimes: [String]
    var list: Bool
    var contents: [MuxClipboardContentDescriptor]

    /// Writes are allowed without confirmation (Ghostty's default
    /// `clipboard-write = allow`); reads ask unless already granted.
    var requiresPrompt: Bool { kind == .read && !granted }
}

nonisolated struct MuxClipboardChunk: Codable, Equatable, Sendable {
    var requestID: UUID
    var contentIndex: Int
    var offset: Int
    var final: Bool
    var data: Data
}

nonisolated struct MuxClipboardResponse: Codable, Equatable, Sendable {
    var requestID: UUID
    var result: MuxClipboardResult
    var contents: [MuxClipboardContentDescriptor]
    var available: [String]
    var remember: Bool
}
nonisolated struct MuxTspApplied: Codable, Equatable, Sendable {
    var paneID: MuxPaneID
    var surfaceID: String?
    var incarnation: UInt64?
    var producerSequence: Int?
    var updateSequence: UInt64
    var offset: Int
    var final: Bool
    var transient: Bool
    var payload: Data
    var reset: Bool?
    var removedBlobIDs: [String]?
    var lazyHeader: Bool?
}

nonisolated struct MuxTspLoadHistory: Codable, Equatable, Sendable {
    var paneID: MuxPaneID
    var surfaceID: String
    var incarnation: UInt64
    var throughNodeID: String?
}

nonisolated struct MuxTspWindow: Codable, Equatable, Sendable {
    var paneID: MuxPaneID
    var surfaceID: String
    var incarnation: UInt64
    var olderCount: Int
}

nonisolated struct MuxTspSearch: Codable, Equatable, Sendable {
    var paneID: MuxPaneID
    var surfaceID: String
    var incarnation: UInt64
    var requestID: UInt64
    var query: String
}

nonisolated struct MuxTspSearchHit: Codable, Equatable, Sendable {
    var nodeID: String
    var count: Int
}

nonisolated struct MuxTspSearchResult: Codable, Equatable, Sendable {
    var paneID: MuxPaneID
    var requestID: UInt64
    var total: Int
    var hits: [MuxTspSearchHit]
}

nonisolated struct MuxTspRendered: Codable, Equatable, Sendable {
    var paneID: MuxPaneID
    var surfaceID: String
    var incarnation: UInt64
    var updateSequence: UInt64
    var consumedTransients: Bool
}

nonisolated struct MuxTspInteraction: Codable, Equatable, Sendable {
    var paneID: MuxPaneID
    var surfaceID: String
    var incarnation: UInt64
    var payload: Data
}


nonisolated struct MuxTabManifest: Codable, Equatable, Sendable {
    var id: MuxTabID
    var customTitle: String?
    var root: MuxPaneNode
    var focusedPaneID: MuxPaneID
    var zoomedPaneID: MuxPaneID?
}

nonisolated struct MuxWindowManifest: Codable, Equatable, Sendable {
    var id: MuxWindowID
    var frame: MuxRect
    var tabs: [MuxTabManifest]
    var selectedTabID: MuxTabID
    /// Global-hotkey quick omp window; never restored on reattach.
    var isQuickOmp: Bool? = nil
}

nonisolated struct MuxWorkspaceManifest: Codable, Equatable, Sendable {
    var windows: [MuxWindowManifest]
    var activeWindowID: MuxWindowID? = nil
    static let empty = MuxWorkspaceManifest(windows: [])

    var paneIDs: [MuxPaneID] {
        windows.flatMap(\.tabs).flatMap { $0.root.paneIDs }
    }

    var effectiveActiveWindowID: MuxWindowID? {
        if let activeWindowID, windows.contains(where: { $0.id == activeWindowID }) {
            return activeWindowID
        }
        return windows.first(where: { $0.isQuickOmp != true })?.id ?? windows.first?.id
    }

    func removing(paneIDs: Set<MuxPaneID>) -> MuxWorkspaceManifest {
        guard !paneIDs.isEmpty else { return self }
        let remainingWindows = windows.compactMap { window -> MuxWindowManifest? in
            var next = window
            next.tabs = window.tabs.compactMap { tab in
                var root: MuxPaneNode? = tab.root
                for paneID in paneIDs { root = root?.removing(paneID) }
                guard let root, let fallback = root.paneIDs.first else { return nil }
                var nextTab = tab
                nextTab.root = root
                if paneIDs.contains(nextTab.focusedPaneID) { nextTab.focusedPaneID = fallback }
                if let zoomed = nextTab.zoomedPaneID, paneIDs.contains(zoomed) {
                    nextTab.zoomedPaneID = nil
                }
                return nextTab
            }
            guard let first = next.tabs.first else { return nil }
            if !next.tabs.contains(where: { $0.id == next.selectedTabID }) {
                next.selectedTabID = first.id
            }
            return next
        }
        let nextActiveWindowID: MuxWindowID?
        if let currentActive = activeWindowID {
            if remainingWindows.contains(where: { $0.id == currentActive }) {
                nextActiveWindowID = currentActive
            } else {
                nextActiveWindowID = remainingWindows.first(where: { $0.isQuickOmp != true })?.id
                    ?? remainingWindows.first?.id
            }
        } else {
            nextActiveWindowID = nil
        }
        return MuxWorkspaceManifest(windows: remainingWindows, activeWindowID: nextActiveWindowID)
    }
}

nonisolated struct MuxPaneLaunch: Codable, Equatable, Sendable {
    var paneID: MuxPaneID
    var inheritWorkingDirectoryFrom: MuxPaneID?
    var initialSize: MuxPaneSize
    var forkSocketPath: String? = nil
    var workingDirectory: String? = nil
    var command: [String]? = nil
    var shellCommand: String? = nil
    var environment: [String: String]? = nil
    var keepOpen: Bool? = nil
}

nonisolated enum MuxScreenFormat: String, Codable, Sendable {
    case plain
    case vt
}

nonisolated struct MuxPaneSummary: Codable, Equatable, Sendable {
    var paneID: MuxPaneID
    var title: String
    var workingDirectory: String?
    var executableBasename: String?
    var foregroundPID: Int32?
    var size: MuxPaneSize
    var exitedStatus: Int32?
    var keepOpen: Bool
    var atPrompt: Bool
    var lastOutputAgeMs: Int
}

nonisolated struct MuxStructuralCommit: Codable, Equatable, Sendable {
    var id: UUID
    var manifest: MuxWorkspaceManifest
    var launches: [MuxPaneLaunch]
    var destroy: [MuxPaneID]
    var baseRevision: UInt64? = nil
}

nonisolated enum MuxAttachKind: String, Codable, Sendable {
    case newOrReplace
    case resume
}

nonisolated enum MuxClearKind: String, Codable, Sendable {
    case viewport
    case history
}

nonisolated struct MuxErrorPayload: Codable, Equatable, Sendable {
    var code: String
    var message: String
}

nonisolated enum MuxMessage: Codable, Sendable {
    case clientHello(major: Int, capabilities: [String]? = nil)
    /// `build` is the running daemon's `daemonBuildTag`; daemons older than this field send none.
    case serverHello(major: Int, instance: UUID, build: String?, capabilities: [String]? = nil)
    case attach(kind: MuxAttachKind, token: UUID)
    case attachManifest(MuxWorkspaceManifest, revision: UInt64? = nil)
    case attachReady
    case attachRejected(MuxErrorPayload)
    case displaced
    case detach(MuxWorkspaceManifest, baseRevision: UInt64? = nil)
    case layoutUpdate(MuxWorkspaceManifest, baseRevision: UInt64? = nil)
    case workspaceSync(manifest: MuxWorkspaceManifest, revision: UInt64, requestFocus: Bool? = nil)
    case structuralCommit(MuxStructuralCommit)
    case structuralResult(id: UUID, manifest: MuxWorkspaceManifest, error: MuxErrorPayload?, revision: UInt64? = nil)
    case paneBootstrapBegin(paneID: MuxPaneID, generation: UInt64)
    case paneReset(paneID: MuxPaneID, generation: UInt64)
    case paneBootstrapGrid(paneID: MuxPaneID, generation: UInt64, size: MuxPaneSize)
    case paneBootstrapEnd(paneID: MuxPaneID, generation: UInt64)
    case paneBootstrapReady(paneID: MuxPaneID, generation: UInt64)
    case paneResize(paneID: MuxPaneID, size: MuxPaneSize)
    case paneResizeApplied(paneID: MuxPaneID, size: MuxPaneSize)
    case paneFocus(paneID: MuxPaneID, focused: Bool)
    case paneVisibility(paneID: MuxPaneID, visible: Bool)
    case paneClear(paneID: MuxPaneID, kind: MuxClearKind)
    case paneClearApplied(paneID: MuxPaneID, kind: MuxClearKind)
    case paneProcessSnapshot(paneID: MuxPaneID, metadata: MuxProcessMetadata)
    case paneProcessMetadata(paneID: MuxPaneID, metadata: MuxProcessMetadata)
    /// `keepOpen == true` instructs the viewer to retain the exited pane (either user `--keep-open`
    /// or an ephemeral control pane retained briefly by the daemon until retirement).
    case paneExit(paneID: MuxPaneID, status: Int32, keepOpen: Bool? = nil)
    case tspApplied(MuxTspApplied)
    case tspInteraction(MuxTspInteraction)
    case tspRendered(MuxTspRendered)
    case tspLoadHistory(MuxTspLoadHistory)
    case tspWindow(MuxTspWindow)
    case tspSearch(MuxTspSearch)
    case tspSearchResult(MuxTspSearchResult)
    case clipboardRequest(MuxClipboardRequest)
    case clipboardChunk(MuxClipboardChunk)
    case clipboardResponse(MuxClipboardResponse)
    case desktopNotification(paneID: MuxPaneID, title: String, body: String)
    case controlAttach(requestID: UUID)
    case controlList(requestID: UUID)
    case controlCreateTab(
        requestID: UUID,
        windowID: MuxWindowID?,
        title: String?,
        launch: MuxPaneLaunch,
        focus: Bool,
        subscribe: Bool,
        ephemeral: Bool
    )
    case controlSplitPane(
        requestID: UUID,
        targetPaneID: MuxPaneID,
        axis: MuxSplitAxis,
        ratio: Double?,
        launch: MuxPaneLaunch,
        focus: Bool,
        subscribe: Bool,
        ephemeral: Bool
    )
    case controlFocus(requestID: UUID, paneID: MuxPaneID)
    case controlRenameTab(requestID: UUID, tabID: MuxTabID, title: String?)
    case controlClose(requestID: UUID, paneIDs: [MuxPaneID])
    case controlSend(requestID: UUID, paneID: MuxPaneID, data: Data)
    case controlReadScreen(
        requestID: UUID,
        paneID: MuxPaneID,
        format: MuxScreenFormat,
        scrollback: Bool,
        lines: Int?
    )
    case controlSubscribe(requestID: UUID, paneID: MuxPaneID, includeScreen: Bool)
    case controlListResult(requestID: UUID, manifest: MuxWorkspaceManifest, panes: [MuxPaneSummary])
    case controlCreateResult(
        requestID: UUID,
        windowID: MuxWindowID,
        tabID: MuxTabID,
        paneID: MuxPaneID
    )
    case controlOk(requestID: UUID, outputSeq: UInt64? = nil)
    case controlReadScreenResult(
        requestID: UUID,
        paneID: MuxPaneID,
        data: Data,
        rows: UInt16,
        columns: UInt16,
        scrollbackRows: Int,
        exitedStatus: Int32?
    )
    case controlSubscribeResult(
        requestID: UUID,
        paneID: MuxPaneID,
        exitedStatus: Int32?,
        atPrompt: Bool,
        lastOutputAgeMs: Int,
        awaitingOutputAfterInput: Bool,
        outputSeq: UInt64
    )
    case controlOutput(paneID: MuxPaneID, outputSeq: UInt64)
    case controlPromptStart(paneID: MuxPaneID)
    case controlPaneClosed(paneID: MuxPaneID, status: Int32?)
    case controlFileUploadBegin(
        requestID: UUID,
        transferID: UUID,
        path: String,
        sourceName: String? = nil,
        size: UInt64,
        mode: UInt16? = nil,
        overwrite: Bool
    )
    case controlFileUploadFinish(requestID: UUID, transferID: UUID)
    case controlFileDownloadBegin(requestID: UUID, transferID: UUID, path: String)
    case controlFileTransferReady(
        requestID: UUID,
        transferID: UUID,
        resolvedPath: String,
        size: UInt64,
        mode: UInt16?,
        chunkSize: Int,
        windowBytes: Int
    )
    case controlFileChunkAck(transferID: UUID, receivedBytes: UInt64)
    case controlFileUploadResult(requestID: UUID, path: String, bytesWritten: UInt64)
    case controlFileDownloadComplete(transferID: UUID, bytesSent: UInt64)
    case controlFileTransferFailed(transferID: UUID, error: MuxErrorPayload)
    case controlFileTransferCancel(transferID: UUID)
    case controlError(requestID: UUID, error: MuxErrorPayload)
    case error(MuxErrorPayload)
}

nonisolated enum MuxFrameTag: UInt8, Sendable {
    case control = 1
    case paneInput = 2
    case paneDisplayLive = 3
    case paneCheckpoint = 4
    case paneInterrupt = 5
    case fileChunk = 6
}

/// FIFO writes with an urgent lane. A framed stream must finish a partially sent
/// frame, whereas a PTY can take an interrupt before the remaining normal input.
nonisolated struct MuxWriteQueue {
    private struct Entry {
        var data: Data
        let bounded: Bool
        let tracksEcho: Bool
    }

    private struct Lane {
        private var entries: [Entry?] = []
        private var head = 0
        private(set) var isPartial = false
        var isEmpty: Bool { head == entries.count }

        mutating func append(_ entry: Entry) {
            entries.append(entry)
        }

        mutating func write(using writer: (Data, Bool) -> Int) -> (written: Int, charged: Int) {
            guard let entry = entries[head] else { preconditionFailure("Missing queued write") }
            let written = writer(entry.data, entry.tracksEcho)
            guard written > 0 else { return (written, 0) }
            isPartial = written < entry.data.count
            if isPartial {
                entries[head]?.data = entry.data.dropFirst(written)
            } else {
                entries[head] = nil
                head += 1
                if isEmpty {
                    entries.removeAll(keepingCapacity: true)
                    head = 0
                } else if head >= 32 && head >= entries.count / 2 {
                    entries.removeFirst(head)
                    head = 0
                }
            }
            return (written, entry.bounded ? written : 0)
        }
    }

    private var normal = Lane()
    private var urgent = Lane()
    private(set) var boundedBytes = 0
    var isEmpty: Bool { normal.isEmpty && urgent.isEmpty }

    mutating func enqueue(_ data: Data, priority: Bool = false, bounded: Bool = true, tracksEcho: Bool = false) {
        let entry = Entry(data: data, bounded: bounded, tracksEcho: tracksEcho)
        if priority { urgent.append(entry) } else { normal.append(entry) }
        if bounded { boundedBytes += data.count }
    }

    mutating func writeNext(preservePartialFrame: Bool = true, using writer: (Data, Bool) -> Int) -> Int {
        guard !isEmpty else { return 0 }
        let result = !urgent.isEmpty && !(preservePartialFrame && normal.isPartial)
            ? urgent.write(using: writer)
            : normal.write(using: writer)
        boundedBytes -= result.charged
        return result.written
    }
}

nonisolated struct MuxFrame: Equatable, Sendable {
    let tag: UInt8
    let payload: Data
}

nonisolated struct MuxFrameDeliveryPump: Sendable {
    static let framesPerTurn = 8
    private static let compactionThreshold = 32

    private var frames: [MuxFrame?] = []
    private var nextIndex = 0

    var isEmpty: Bool { nextIndex >= frames.count }
    var shouldPauseReads: Bool { !isEmpty }
    var bufferedCount: Int { frames.count - nextIndex }
    var storageSlotCount: Int { frames.count }
    var first: MuxFrame? {
        guard nextIndex < frames.count else { return nil }
        return frames[nextIndex]
    }

    mutating func append(contentsOf newFrames: [MuxFrame]) {
        guard !newFrames.isEmpty else { return }
        if isEmpty {
            frames = newFrames.map(Optional.some)
            nextIndex = 0
        } else {
            frames.append(contentsOf: newFrames.map(Optional.some))
        }
    }

    mutating func removeFirst() {
        guard nextIndex < frames.count else { return }
        // Release the frame's Data immediately. Compact periodically rather
        // than retaining every delivered slot until the whole backlog drains.
        frames[nextIndex] = nil
        nextIndex += 1
        if isEmpty {
            removeAll()
        } else if nextIndex >= Self.compactionThreshold,
                  nextIndex * 2 >= frames.count {
            frames.removeFirst(nextIndex)
            nextIndex = 0
        }
    }

    mutating func removeAll() {
        frames.removeAll(keepingCapacity: false)
        nextIndex = 0
    }
}

nonisolated enum MuxProtocolError: LocalizedError, Equatable, Sendable {
    case invalidEndpoint(String)
    case oversizedFrame(Int)
    case malformedFrame(String)
    case malformedMessage(String)
    case chunkOrder
    case chunkLimit

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint(let message), .malformedFrame(let message), .malformedMessage(let message): message
        case .oversizedFrame(let bytes): "mux frame exceeds limit (\(bytes) bytes)"
        case .chunkOrder: "out-of-order mux data chunk"
        case .chunkLimit: "mux data transfer exceeds limit"
        }
    }
}

nonisolated enum MuxFrameEncoder {
    private static let jsonEncoder = JSONEncoder()
    private static let jsonDecoder = JSONDecoder()

    static func encode(tag: UInt8, payload: Data) throws -> Data {
        let length = payload.count + 1
        guard length <= MuxLimits.frameBytes else { throw MuxProtocolError.oversizedFrame(length) }
        var result = Data(capacity: length + 4)
        var big = UInt32(length).bigEndian
        withUnsafeBytes(of: &big) { result.append(contentsOf: $0) }
        result.append(tag)
        result.append(payload)
        return result
    }

    static func control(_ message: MuxMessage) throws -> Data {
        try encode(tag: MuxFrameTag.control.rawValue, payload: jsonEncoder.encode(message))
    }

    static func decodeControl(_ payload: Data) throws -> MuxMessage {
        do { return try jsonDecoder.decode(MuxMessage.self, from: payload) }
        catch { throw MuxProtocolError.malformedMessage(error.localizedDescription) }
    }

    static func paneBytes(tag: MuxFrameTag, paneID: MuxPaneID, generation: UInt64 = 0, bytes: Data) throws -> Data {
        guard bytes.count <= MuxLimits.dataChunkBytes else { throw MuxProtocolError.oversizedFrame(bytes.count) }
        var payload = Data(capacity: 24 + bytes.count)
        var uuid = paneID.rawValue.uuid
        withUnsafeBytes(of: &uuid) { payload.append(contentsOf: $0) }
        var bigGeneration = generation.bigEndian
        withUnsafeBytes(of: &bigGeneration) { payload.append(contentsOf: $0) }
        payload.append(bytes)
        return try encode(tag: tag.rawValue, payload: payload)
    }

    static func decodePaneBytes(_ payload: Data) throws -> (MuxPaneID, UInt64, Data) {
        guard payload.count >= 24 else { throw MuxProtocolError.malformedFrame("pane frame is truncated") }
        let uuidBytes = payload.prefix(16)
        let tuple: uuid_t = uuidBytes.withUnsafeBytes { raw in
            let b = raw.bindMemory(to: UInt8.self)
            return (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])
        }
        let generation = payload.subdata(in: 16..<24).withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(as: UInt64.self)) }
        return (MuxPaneID(rawValue: UUID(uuid: tuple)), generation, Data(payload.dropFirst(24)))
    }

    static func fileChunk(transferID: UUID, offset: UInt64, bytes: Data) throws -> Data {
        guard bytes.count <= MuxLimits.fileChunkBytes else { throw MuxProtocolError.oversizedFrame(bytes.count) }
        var payload = Data(capacity: 24 + bytes.count)
        var uuid = transferID.uuid
        withUnsafeBytes(of: &uuid) { payload.append(contentsOf: $0) }
        var bigOffset = offset.bigEndian
        withUnsafeBytes(of: &bigOffset) { payload.append(contentsOf: $0) }
        payload.append(bytes)
        return try encode(tag: MuxFrameTag.fileChunk.rawValue, payload: payload)
    }

    static func decodeFileChunk(_ payload: Data) throws -> (transferID: UUID, offset: UInt64, bytes: Data) {
        guard payload.count >= 24 else { throw MuxProtocolError.malformedFrame("file chunk frame is truncated") }
        let chunkByteCount = payload.count - 24
        guard chunkByteCount <= MuxLimits.fileChunkBytes else {
            throw MuxProtocolError.oversizedFrame(chunkByteCount)
        }
        let uuidBytes = payload.prefix(16)
        let tuple: uuid_t = uuidBytes.withUnsafeBytes { raw in
            let b = raw.bindMemory(to: UInt8.self)
            return (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])
        }
        let offset = payload.subdata(in: 16..<24).withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(as: UInt64.self)) }
        return (UUID(uuid: tuple), offset, Data(payload.dropFirst(24)))
    }
}

nonisolated struct MuxFrameDecoder: Sendable {
    private var buffer = Data()
    private var expectedLength: Int?

    mutating func append(_ data: Data) throws -> [MuxFrame] {
        if !data.isEmpty { buffer.append(data) }
        var frames: [MuxFrame] = []
        while true {
            if expectedLength == nil {
                guard buffer.count >= 4 else { break }
                let length = buffer.prefix(4).withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
                guard length > 0 else { throw MuxProtocolError.malformedFrame("zero-length mux frame") }
                guard length <= MuxLimits.frameBytes else {
                    buffer.removeAll(keepingCapacity: false)
                    throw MuxProtocolError.oversizedFrame(length)
                }
                buffer.removeFirst(4)
                expectedLength = length
            }
            guard let length = expectedLength, buffer.count >= length else { break }
            let body = buffer.prefix(length)
            frames.append(MuxFrame(tag: body[body.startIndex], payload: Data(body.dropFirst())))
            buffer.removeFirst(length)
            expectedLength = nil
        }
        return frames
    }
}

nonisolated enum MuxLaunchdSpawnState: Equatable, Sendable {
    case pending
    case ran
    case failed(String)

    static func field(_ key: String, in description: String) -> String? {
        let prefix = "\t\(key) = "
        for line in description.split(separator: "\n", omittingEmptySubsequences: false) {
            guard line.hasPrefix(prefix) else { continue }
            return line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    static func parse(_ description: String) -> MuxLaunchdSpawnState {
        let state = field("state", in: description)
        if state == "xpcproxy" {
            return .pending
        }
        if field("job state", in: description) == "spawn failed" {
            let reason = field("last exit reason", in: description)
                ?? field("last exit code", in: description)
                ?? "spawn failed"
            return .failed(reason)
        }
        if state == "spawn scheduled" {
            return .pending
        }
        if state == "not running", field("pid", in: description) == nil,
           let exitCode = field("last exit code", in: description),
           !exitCode.isEmpty, exitCode != "0" {
            return .failed(exitCode)
        }
        return .ran
    }
}

