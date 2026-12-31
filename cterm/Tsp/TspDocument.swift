import Foundation

/// Validation / op failure emitted back as `{"ev":"error",...}` per TSP v1 §5.2.
struct TspFrameError: Equatable, Sendable {
    let opIndex: Int?
    let message: String
}

struct TspReclaimProtection: Equatable, Sendable {
    var nodeIDsBySurface: [String: Set<String>] = [:]
    var blobIDs: Set<String> = []

    func protects(surfaceID: String, nodeID: String) -> Bool {
        nodeIDsBySurface[surfaceID]?.contains(nodeID) == true
    }
}

struct TspMoveSummary: Sendable, Equatable {
    let nodeID: String
    /// Top-level `main` child containing `nodeID` before the move (`nil` if outside `main`).
    let sourceMainChildID: String?
    /// Top-level `main` child containing `nodeID` after the move (`nil` if outside `main`).
    let destinationMainChildID: String?
    /// Destination parent ID.
    let destinationParentID: String
    /// Destination `before` sibling ID (`nil` = appended at end).
    let destinationBeforeID: String?
}

struct TspAddedMainChild: Sendable, Equatable {
    let id: String
    let beforeID: String?
}

struct TspFrameApplyResult: Sendable {
    var errors: [TspFrameError]
    var retainedByteDelta: Int
    var canonicalOperations: [TspValue]
    var moves: [TspMoveSummary] = []
    var navigationTargets: [String] = []
    var addedMainChildren: [TspAddedMainChild] = []

    var isEmpty: Bool { errors.isEmpty }
    var count: Int { errors.count }
}

/// Retained node inside a TSP `Document` (§5.1).
final class TspNode {
    let id: String
    let kind: String
    var props: [String: TspValue]
    var children: [String]
    var parentId: String?
    var settled: Bool = false
    var version: UInt64
    var subtreeVersion: UInt64
    /// Monotonic local start timestamps (`nowMs - age`) for duration keys (§5.4).
    var ageStarts: [String: Double] = [:]
    /// The `age` last sent per duration key; a negative one makes that key a countdown.
    var ageSent: [String: Double] = [:]
    var lastMutationSequence: Int = 0
    var estimatedBytes: Int = 0

    init(
        id: String,
        kind: String,
        props: [String: TspValue],
        parentId: String?,
        version: UInt64,
        nowMs: Double
    ) {
        self.id = id
        self.kind = kind
        self.props = props
        self.children = []
        self.parentId = parentId
        self.version = version
        self.subtreeVersion = version
        updateAgeStarts(from: props, nowMs: nowMs)
        recomputeEstimatedBytes()
    }

    /// An exact copy of `node`'s retained state, without re-deriving age anchors or byte estimates.
    init(copying node: TspNode) {
        id = node.id
        kind = node.kind
        props = node.props
        children = node.children
        parentId = node.parentId
        settled = node.settled
        version = node.version
        subtreeVersion = node.subtreeVersion
        ageStarts = node.ageStarts
        ageSent = node.ageSent
        lastMutationSequence = node.lastMutationSequence
        estimatedBytes = node.estimatedBytes
    }

    var siblingKey: String? {
        props["key"]?.stringValue
    }

    var role: String? {
        props["role"]?.stringValue
    }

    var isHidden: Bool {
        props["hidden"]?.boolValue == true
    }

    func updateAgeStarts(from patch: [String: TspValue], nowMs: Double) {
        // Every arrival of a top-level `age` re-anchors, even an unchanged value (a reset countdown).
        if let age = patch["age"]?.numberValue {
            ageStarts["age"] = nowMs - age
            ageSent["age"] = age
        } else if patch["age"]?.isNull == true {
            clearAge("age")
        }
        // Nested age paths used by `agent` kind (§5.4) re-anchor only when the value changes, so
        // resending `stats` for another field keeps its clock running smoothly.
        for nestedKey in ["stats", "tool", "retry"] {
            let key = "\(nestedKey).age"
            if let nested = patch[nestedKey]?.objectValue {
                if let age = nested["age"]?.numberValue {
                    if ageSent[key] != age || ageStarts[key] == nil {
                        ageStarts[key] = nowMs - age
                        ageSent[key] = age
                    }
                } else if nested["age"]?.isNull == true {
                    clearAge(key)
                }
            } else if patch[nestedKey]?.isNull == true {
                clearAge(key)
            }
        }
    }

    private func clearAge(_ key: String) {
        ageStarts.removeValue(forKey: key)
        ageSent.removeValue(forKey: key)
    }

    /// Whether duration `key` counts down (it arrived negative) rather than up.
    func isCountdown(key: String = "age") -> Bool {
        (ageSent[key] ?? 0) < 0
    }

    /// Signed age at `nowMs`: a count-up grows from its anchor; a countdown is minus the time left
    /// and stops at 0, never turning into a count-up.
    func signedAgeMs(key: String = "age", nowMs: Double) -> Double? {
        guard let start = ageStarts[key] else { return nil }
        let age = nowMs - start
        return isCountdown(key: key) ? min(0, age) : age
    }

    /// Milliseconds to show for duration `key`: time elapsed, or time left on a countdown.
    func displayedAgeMs(key: String = "age", nowMs: Double) -> Double? {
        guard let age = signedAgeMs(key: key, nowMs: nowMs) else { return nil }
        return isCountdown(key: key) ? -age : age
    }

    func recomputeEstimatedBytes() {
        var bytes = 160 + id.utf8.count + kind.utf8.count
        for (k, v) in props {
            bytes += k.utf8.count + v.estimatedBytes
        }
        estimatedBytes = bytes
    }
}

/// Retained document tree for a single TSP surface (§5).
final class TspDocument {
    static let maxNodes = 200_000
    static let maxDepth = 64
    static let textKinds: Set<String> = [
        "text", "md", "doc", "code", "ansi", "math", "editor", "input", "shimmer", "el",
    ]

    let surfaceId: String
    private(set) var nodes: [String: TspNode] = [:]
    private(set) var versionClock: UInt64 = 1
    private(set) var totalEstimatedBytes: Int = 0
    private(set) var focusedId: String?
    private(set) var suspended: Bool = false
    /// Node IDs whose role is `omp.ask.card` or `omp.editor.ask` for O(1) `activeAskNode` fast-exit.
    private(set) var askCardNodeIds: Set<String> = []
    var pendingReveal: (id: String, align: String)?
    var pendingScroll: (id: String, amount: String)?

    init(surfaceId: String, nowMs: Double = ProcessInfo.processInfo.systemUptime * 1000) {
        self.surfaceId = surfaceId
        let root = TspNode(
            id: surfaceId,
            kind: "col",
            props: [:],
            parentId: nil,
            version: 1,
            nowMs: nowMs
        )
        nodes[surfaceId] = root
        totalEstimatedBytes = root.estimatedBytes
    }

    var root: TspNode { nodes[surfaceId]! }
    /// Whether the document holds any node besides its root.
    var holdsNode: Bool { nodes.count > 1 }
    var mainNode: TspNode? { nodes["main"] }
    var dockNode: TspNode? { nodes["dock"] }
    var layerNode: TspNode? { nodes["layer"] }

    func node(_ id: String) -> TspNode? {
        nodes[id]
    }

    var mainChildIDs: [String] {
        nodes["main"]?.children ?? []
    }

    /// Returns the direct child of `"main"` that contains `nodeID` (or `nodeID` itself if it is
    /// a direct child of `"main"`), or `nil` if `nodeID` is not inside `"main"`.
    func topLevelMainChildID(of nodeID: String) -> String? {
        guard nodeID != "main", nodes[nodeID] != nil else { return nil }
        var cur = nodeID
        while let parent = nodes[cur]?.parentId {
            if parent == "main" { return cur }
            cur = parent
        }
        return nil
    }

    func depth(of id: String) -> Int {
        var d = 0
        var cur = nodes[id]?.parentId
        while let parent = cur {
            d += 1
            cur = nodes[parent]?.parentId
        }
        return d
    }

    func isDescendant(_ candidateId: String, of ancestorId: String) -> Bool {
        var cur: String? = candidateId
        while let id = cur {
            if id == ancestorId { return true }
            cur = nodes[id]?.parentId
        }
        return false
    }

    /// Apply all ops in a frame sequentially. Growing operations reserve from the
    /// daemon-wide pool before their mutation is committed; rejected operations
    /// leave the document byte-for-byte unchanged while later operations continue.
    /// Upper bound on `totalEstimatedBytes` growth for a single op; `0` means the op can never grow
    /// retained bytes, `nil` means malformed/unknown (take the conservative path).
    private static func estimatedMaxByteGrowth(opName: String, args: [TspValue]) -> Int? {
        switch opName {
        case "del", "move", "settle", "focus", "reveal", "scroll", "suspend", "resume":
            return 0
        case "text":
            guard args.count >= 4, let str = args[3].stringValue else { return nil }
            return str.utf8.count + 32
        case "splice":
            guard args.count >= 5, let str = args[4].stringValue else { return nil }
            return str.utf8.count + 32
        case "set":
            guard args.count >= 3, args[2].objectValue != nil else { return nil }
            return args[2].estimatedBytes + 64
        case "add":
            guard args.count >= 5 else { return nil }
            func countSubtreeNodes(_ value: TspValue) -> Int {
                guard case let .object(dict) = value else { return 1 }
                var count = 1
                if case let .array(children)? = dict["c"] {
                    for child in children {
                        count += countSubtreeNodes(child)
                    }
                }
                return count
            }
            return countSubtreeNodes(args[4]) * 160 + args[4].estimatedBytes
        default:
            return nil
        }
    }

    func applyFrame(
        ops: [TspValue],
        nowMs: Double = ProcessInfo.processInfo.systemUptime * 1000,
        producerSequence: Int? = nil,
        requestRetainedCapacity: ((Int, TspReclaimProtection) -> Bool)? = nil,
        availableRetainedBytes: (() -> Int)? = nil
    ) -> TspFrameApplyResult {
        let initialBytes = totalEstimatedBytes
        var errors: [TspFrameError] = []
        var canonical: [TspValue] = []
        var moves: [TspMoveSummary] = []
        var navigationTargets: [String] = []
        var addedMainChildren: [TspAddedMainChild] = []
        for (idx, rawOp) in ops.enumerated() {
            guard let arr = rawOp.arrayValue, let opName = arr.first?.stringValue else {
                errors.append(TspFrameError(opIndex: idx, message: "malformed op"))
                continue
            }
            let preMoveSourceMainChild: String? = (opName == "move" && arr.count >= 4)
                ? arr[1].stringValue.flatMap { topLevelMainChildID(of: $0) }
                : nil
            // Only admission control rolls an applied op back. Non-growing ops and ops whose
            // worst-case growth fits in available pool headroom bypass the O(N) whole-document
            // snapshot and double-apply completely.
            let maxGrowth = requestRetainedCapacity == nil ? 0 : Self.estimatedMaxByteGrowth(opName: opName, args: arr)
            let canBypassSnapshot: Bool
            if requestRetainedCapacity == nil || maxGrowth == 0 {
                canBypassSnapshot = true
            } else if let maxGrowth, let availableRetainedBytes, availableRetainedBytes() >= maxGrowth {
                canBypassSnapshot = true
            } else {
                canBypassSnapshot = false
            }
            let snapshot = canBypassSnapshot ? nil : snapshotState()
            let before = totalEstimatedBytes
            if let err = applyOp(opName, args: arr, nowMs: nowMs) {
                errors.append(TspFrameError(opIndex: idx, message: err))
                continue
            }
            let delta = totalEstimatedBytes - before
            if delta > 0, let requestRetainedCapacity, let snapshot {
                let protection = reclaimProtection(for: arr)
                // Admission may reclaim settled siblings from this document
                // and publish their canonical deletes. Restore the staged
                // operation before asking so those reclaims remain committed
                // even if the new growth is rejected.
                restoreState(snapshot)
                guard requestRetainedCapacity(delta, protection) else {
                    errors.append(TspFrameError(
                        opIndex: idx,
                        message: "retained-state pool exhausted"
                    ))
                    continue
                }
                if let err = applyOp(opName, args: arr, nowMs: nowMs) {
                    errors.append(TspFrameError(opIndex: idx, message: err))
                    continue
                }
            }
            if let producerSequence {
                markMutation(for: arr, sequence: producerSequence)
            }
            switch opName {
            case "move" where arr.count >= 4:
                if let id = arr[1].stringValue, let newParentId = arr[2].stringValue {
                    moves.append(TspMoveSummary(
                        nodeID: id,
                        sourceMainChildID: preMoveSourceMainChild,
                        destinationMainChildID: topLevelMainChildID(of: id),
                        destinationParentID: newParentId,
                        destinationBeforeID: arr[3].stringValue
                    ))
                }
            case "reveal", "scroll":
                if arr.count >= 2, let id = arr[1].stringValue {
                    navigationTargets.append(id)
                }
            case "focus":
                if arr.count >= 2, let id = arr[1].stringValue {
                    navigationTargets.append(id)
                }
            case "add" where arr.count >= 5:
                if let id = arr[1].stringValue, arr[2].stringValue == "main" {
                    addedMainChildren.append(TspAddedMainChild(
                        id: id,
                        beforeID: arr[3].stringValue
                    ))
                }
            default:
                break
            }
            canonical.append(rawOp)
        }
        return TspFrameApplyResult(
            errors: errors,
            retainedByteDelta: totalEstimatedBytes - initialBytes,
            canonicalOperations: canonical,
            moves: moves,
            navigationTargets: navigationTargets,
            addedMainChildren: addedMainChildren
        )
    }

    /// Recreate retained state using existing TSP operations. Transient reveal and
    /// scroll requests are intentionally omitted.
    func canonicalRestoreOps(nowMs: Double = ProcessInfo.processInfo.systemUptime * 1000) -> [[TspValue]] {
        buildRestoreOps(nowMs: nowMs, includeMainChildren: true).groups
    }

    /// Recreate retained state for a lazy chat header: `main` without its children, plus `dock`,
    /// `layer`, and any other root children, together with `suspend` and non-main-child `focus`.
    func canonicalRestoreHeaderOps(
        nowMs: Double = ProcessInfo.processInfo.systemUptime * 1000
    ) -> (groups: [[TspValue]], referencedBlobIDs: Set<String>) {
        let built = buildRestoreOps(nowMs: nowMs, includeMainChildren: false)
        return (built.groups, built.referencedBlobIDs)
    }

    /// Recreate a single direct child of `main`, inserted before `beforeID` (or appended when `nil`).
    func canonicalRestoreMainChildOps(
        childID: String,
        beforeID: String?,
        nowMs: Double = ProcessInfo.processInfo.systemUptime * 1000
    ) -> (groups: [[TspValue]], referencedBlobIDs: Set<String>, encodedBytes: Int)? {
        guard let child = nodes[childID], child.parentId == "main" else { return nil }
        return buildRestoreOps(
            nowMs: nowMs,
            includeMainChildren: true,
            onlyMainChild: (child: child, beforeID: beforeID)
        )
    }

    private func buildRestoreOps(
        nowMs: Double,
        includeMainChildren: Bool,
        onlyMainChild: (child: TspNode, beforeID: String?)? = nil
    ) -> (groups: [[TspValue]], referencedBlobIDs: Set<String>, encodedBytes: Int) {
        var operations: [(value: TspValue, encodedBytes: Int)] = []
        var longTexts: [(String, String)] = []
        var includedNodeIDs: [String] = []
        var referencedBlobs = Set<String>()

        func append(_ operation: TspValue) {
            let body: TspValue = .object([
                "sf": .string(surfaceId), "s": .number(1), "ops": .array([operation]),
            ])
            operations.append((operation, (try? body.toJSONData())?.count ?? Int.max))
        }

        func collectBlobs(_ value: TspValue) {
            switch value {
            case .string(let string):
                let normalized = string.lowercased()
                if normalized.count == 64, normalized.allSatisfy(\.isHexDigit) {
                    referencedBlobs.insert(normalized)
                }
            case .array(let values): values.forEach(collectBlobs)
            case .object(let values): values.values.forEach(collectBlobs)
            case .null, .bool, .number: break
            }
        }

        func restoredProps(_ node: TspNode) -> [String: TspValue] {
            var props = node.props
            for path in node.ageStarts.keys {
                let signed = node.signedAgeMs(key: path, nowMs: nowMs) ?? 0
                let elapsed = TspValue.number(node.isCountdown(key: path) ? signed : max(0, signed))
                if path == "age" {
                    props["age"] = elapsed
                } else {
                    let parts = path.split(separator: ".", maxSplits: 1).map(String.init)
                    guard parts.count == 2 else { continue }
                    var nested = props[parts[0]]?.objectValue ?? [:]
                    nested[parts[1]] = elapsed
                    props[parts[0]] = .object(nested)
                }
            }
            if let text = props["text"]?.stringValue,
               text.utf8.count > TspWire.advertisedApcBytes {
                props["text"] = .string("")
                longTexts.append((node.id, text))
            }
            return props
        }

        // Restore one node at a time in parent-first order. A subtree may
        // have grown across many valid producer frames and therefore cannot
        // safely be encoded as one recursive add operation.
        func appendNode(_ node: TspNode, parentID: String, beforeID: String? = nil) {
            includedNodeIDs.append(node.id)
            append(.array([
                .string("add"), .string(node.id), .string(parentID),
                beforeID.map(TspValue.string) ?? .null,
                .object(["id": .string(node.id), "k": .string(node.kind)]),
            ]))
            let props = restoredProps(node)
            for key in props.keys.sorted() {
                guard let value = props[key] else { continue }
                collectBlobs(value)
                append(.array([
                    .string("set"), .string(node.id), .object([key: value]),
                ]))
            }
            if !includeMainChildren && node.id == "main" {
                return
            }
            for childID in node.children {
                if let child = nodes[childID] { appendNode(child, parentID: node.id) }
            }
        }

        if let onlyMainChild {
            appendNode(onlyMainChild.child, parentID: "main", beforeID: onlyMainChild.beforeID)
        } else {
            for childID in root.children {
                if let child = nodes[childID] { appendNode(child, parentID: surfaceId) }
            }
        }

        for (id, text) in longTexts {
            var utf16Offset = 0
            var start = text.startIndex
            while start < text.endIndex {
                var end = start
                var bytes = 0
                while end < text.endIndex {
                    let next = text.index(after: end)
                    let amount = text[end..<next].utf8.count
                    if bytes + amount > TspWire.advertisedApcBytes, end > start { break }
                    bytes += amount
                    end = next
                }
                let chunk = String(text[start..<end])
                append(.array([
                    .string("splice"), .string(id), .number(Double(utf16Offset)),
                    .number(0), .string(chunk),
                ]))
                utf16Offset += chunk.utf16.count
                start = end
            }
        }

        if onlyMainChild != nil {
            let includedSet = Set(includedNodeIDs)
            for id in includedNodeIDs {
                if let node = nodes[id], node.settled {
                    append(.array([.string("settle"), .string(node.id)]))
                }
            }
            if let focusedId, includedSet.contains(focusedId) {
                append(.array([.string("focus"), .string(focusedId)]))
            }
        } else {
            let includedSet = Set(includedNodeIDs)
            for id in includedNodeIDs {
                if let node = nodes[id], node.id != surfaceId, node.settled {
                    append(.array([.string("settle"), .string(node.id)]))
                }
            }
            if suspended { append(.array([.string("suspend")])) }
            if let focusedId, includedSet.contains(focusedId) {
                append(.array([.string("focus"), .string(focusedId)]))
            }
        }

        var groups: [[TspValue]] = []
        var current: [TspValue] = []
        var currentBytes = 0
        var totalBytes = 0
        for operation in operations {
            totalBytes += operation.encodedBytes
            if !current.isEmpty,
               operation.encodedBytes > TspWire.maxMessageReassembledBytes
                    - min(TspWire.maxMessageReassembledBytes, currentBytes) {
                groups.append(current)
                current = []
                currentBytes = 0
            }
            current.append(operation.value)
            currentBytes = min(
                TspWire.maxMessageReassembledBytes,
                currentBytes + operation.encodedBytes
            )
        }
        if !current.isEmpty { groups.append(current) }
        return (groups, referencedBlobs, totalBytes)
    }

    /// Search the given direct children of `main` (in document order) using `TspFindText`.
    /// Returns total match count across all given children and per-child counts for up to
    /// `maxHits` matching children nearest the window (the suffix of matching children).
    func searchMainChildren(
        childIDs: [String],
        query: String,
        maxHits: Int = 2048
    ) -> (total: Int, hits: [(nodeID: String, count: Int)]) {
        guard !query.isEmpty, !childIDs.isEmpty else { return (0, []) }
        var total = 0
        var perChild: [(nodeID: String, count: Int)] = []

        func walkSubtree(_ id: String, count: inout Int) {
            guard let node = nodes[id], !node.isHidden else { return }
            let text = TspFindText.searchableText(of: node, in: self)
            if !text.isEmpty {
                count += TspFindText.count(of: query, in: text)
            }
            for child in node.children {
                walkSubtree(child, count: &count)
            }
        }

        for childID in childIDs {
            var childCount = 0
            walkSubtree(childID, count: &childCount)
            if childCount > 0 {
                total += childCount
                perChild.append((childID, childCount))
            }
        }
        if perChild.count > maxHits {
            perChild = Array(perChild.suffix(maxHits))
        }
        return (total, perChild)
    }

    /// Remove acknowledged settled direct children of `main`, oldest first.
    func reclaimSettledMainChildren(
        bytes: Int,
        acknowledgedThrough: Int,
        excluding protection: TspReclaimProtection
    ) -> (ids: [String], freedBytes: Int) {
        guard bytes > 0, let main = nodes["main"] else { return ([], 0) }
        var ids: [String] = []
        var freed = 0
        for childID in main.children {
            guard freed < bytes, let child = nodes[childID], child.settled,
                  child.lastMutationSequence <= acknowledgedThrough,
                  !subtree(childID).contains(where: {
                      protection.protects(surfaceID: surfaceId, nodeID: $0)
                  }) else { continue }
            let before = totalEstimatedBytes
            removeSubtree(childID)
            freed += max(0, before - totalEstimatedBytes)
            ids.append(childID)
        }
        return (ids, freed)
    }

    var referencedBlobIDs: Set<String> {
        var result = Set<String>()
        func visit(_ value: TspValue) {
            switch value {
            case .string(let string):
                let normalized = string.lowercased()
                if normalized.count == 64, normalized.allSatisfy(\.isHexDigit) {
                    result.insert(normalized)
                }
            case .array(let values): values.forEach(visit)
            case .object(let values): values.values.forEach(visit)
            case .null, .bool, .number: break
            }
        }
        for node in nodes.values { node.props.values.forEach(visit) }
        return result
    }

    /// Whether `id` (lowercased 64-char hex) is referenced by any non-`main` node (`dock`, `layer`,
    /// root) or any `main` child currently loaded on a lazy client.
    func referencesBlob(_ id: String, loadedMainChildIDs: Set<String>) -> Bool {
        func contains(_ value: TspValue) -> Bool {
            switch value {
            case .string(let string):
                return string.count == 64 && string.lowercased() == id
            case .array(let values):
                return values.contains(where: contains)
            case .object(let values):
                return values.values.contains(where: contains)
            case .null, .bool, .number:
                return false
            }
        }
        for node in nodes.values {
            guard node.props.values.contains(where: contains) else { continue }
            if let mainChildID = topLevelMainChildID(of: node.id) {
                if loadedMainChildIDs.contains(mainChildID) { return true }
            } else {
                return true
            }
        }
        return false
    }

    /// Evict oldest settled direct children of `main` until `totalEstimatedBytes <= budgetBytes` (§6.3).
    func evictSettledMainChildren(budgetBytes: Int) -> [String] {
        guard totalEstimatedBytes > budgetBytes, let main = nodes["main"] else { return [] }
        var evicted: [String] = []
        let candidates = main.children
        for childId in candidates {
            if totalEstimatedBytes <= budgetBytes { break }
            guard let child = nodes[childId], child.settled else { continue }
            removeSubtree(childId)
            evicted.append(childId)
        }
        return evicted
    }

    /// Drop `dock`, `layer`, and `focus` on `x` (`keep: true`) per §4.2.
    func closeKeepMain() {
        if nodes["dock"] != nil { removeSubtree("dock") }
        if nodes["layer"] != nil { removeSubtree("layer") }
        focusedId = nil
        pendingReveal = nil
        pendingScroll = nil
    }

    private struct DocumentState {
        var nodes: [String: TspNode]
        var askCardNodeIds: Set<String>
        var versionClock: UInt64
        var totalEstimatedBytes: Int
        var focusedId: String?
        var suspended: Bool
        var pendingReveal: (id: String, align: String)?
        var pendingScroll: (id: String, amount: String)?
    }

    private func snapshotState() -> DocumentState {
        var copies: [String: TspNode] = [:]
        copies.reserveCapacity(nodes.count)
        for (id, node) in nodes {
            copies[id] = TspNode(copying: node)
        }
        return DocumentState(
            nodes: copies,
            askCardNodeIds: askCardNodeIds,
            versionClock: versionClock,
            totalEstimatedBytes: totalEstimatedBytes,
            focusedId: focusedId,
            suspended: suspended,
            pendingReveal: pendingReveal,
            pendingScroll: pendingScroll
        )
    }

    private func restoreState(_ state: DocumentState) {
        nodes = state.nodes
        askCardNodeIds = state.askCardNodeIds
        versionClock = state.versionClock
        totalEstimatedBytes = state.totalEstimatedBytes
        focusedId = state.focusedId
        suspended = state.suspended
        pendingReveal = state.pendingReveal
        pendingScroll = state.pendingScroll
    }

    private static func isAskRole(_ role: String?) -> Bool {
        role == "omp.ask.card" || role == "omp.editor.ask"
    }

    private func subtree(_ id: String) -> [String] {
        guard let node = nodes[id] else { return [] }
        return [id] + node.children.flatMap(subtree)
    }

    private func reclaimProtection(for operation: [TspValue]) -> TspReclaimProtection {
        var blobIDs = Set<String>()
        func collect(_ value: TspValue) {
            switch value {
            case .string(let string):
                let normalized = string.lowercased()
                if normalized.count == 64,
                   normalized.allSatisfy({ $0.isHexDigit }) {
                    blobIDs.insert(normalized)
                }
            case .array(let values):
                values.forEach(collect)
            case .object(let values):
                values.values.forEach(collect)
            case .null, .bool, .number:
                break
            }
        }
        operation.forEach(collect)
        return TspReclaimProtection(
            nodeIDsBySurface: [surfaceId: affectedNodeIDs(for: operation)],
            blobIDs: blobIDs
        )
    }

    /// The operation's target and parent with all their ancestors.
    private func affectedNodeIDs(for operation: [TspValue]) -> Set<String> {
        var nodeIDs = Set<String>()
        if operation.count > 1, let id = operation[1].stringValue {
            var current: String? = id
            while let value = current {
                nodeIDs.insert(value)
                current = nodes[value]?.parentId
            }
        }
        if operation.count > 2, let parent = operation[2].stringValue {
            var current: String? = parent
            while let value = current {
                nodeIDs.insert(value)
                current = nodes[value]?.parentId
            }
        }
        return nodeIDs
    }

    private func markMutation(for operation: [TspValue], sequence: Int) {
        for id in affectedNodeIDs(for: operation) {
            nodes[id]?.lastMutationSequence = sequence
        }
    }

    // MARK: - Private Op Implementations

    private func nextVersion() -> UInt64 {
        versionClock &+= 1
        return versionClock
    }

    private func touch(_ id: String, unsettle: Bool) {
        let v = nextVersion()
        var cur: String? = id
        var first = true
        while let nodeId = cur, let node = nodes[nodeId] {
            if first {
                node.version = v
                first = false
            }
            node.subtreeVersion = v
            if unsettle {
                node.settled = false
            }
            cur = node.parentId
        }
    }

    private func applyOp(_ name: String, args: [TspValue], nowMs: Double) -> String? {
        switch name {
        case "add":
            return applyAdd(args: args, nowMs: nowMs)
        case "set":
            return applySet(args: args, nowMs: nowMs)
        case "text":
            return applyText(args: args)
        case "splice":
            return applySplice(args: args)
        case "move":
            return applyMove(args: args)
        case "del":
            return applyDel(args: args)
        case "settle":
            return applySettle(args: args)
        case "focus":
            return applyFocus(args: args)
        case "reveal":
            return applyReveal(args: args)
        case "scroll":
            return applyScroll(args: args)
        case "suspend":
            suspended = true
            return nil
        case "resume":
            suspended = false
            return nil
        default:
            return "unknown op '\(name)'"
        }
    }
    private struct ValidationError: Error {
        let message: String
    }

    private struct ValidatedSubtreeNode {
        let id: String
        let kind: String
        let props: [String: TspValue]
        let children: [ValidatedSubtreeNode]
    }

    private func applyAdd(args: [TspValue], nowMs: Double) -> String? {
        guard args.count >= 5,
              let id = args[1].stringValue, !id.isEmpty,
              let parentId = args[2].stringValue,
              let nodeObj = args[4].objectValue else {
            return "invalid add arguments"
        }
        guard let parent = nodes[parentId] else {
            return "unknown parent '\(parentId)'"
        }
        let beforeId: String?
        if args[3].isNull {
            beforeId = nil
        } else if let b = args[3].stringValue {
            guard parent.children.contains(b) else {
                return "before '\(b)' is not a child of '\(parentId)'"
            }
            beforeId = b
        } else {
            return "invalid before argument"
        }

        // Validate entire subtree before mutating (§5.2).
        var seenIds = Set<String>()
        var addedCount = 0
        let parentDepth = depth(of: parentId)

        func validate(_ obj: [String: TspValue], expectedId: String?, depth: Int) -> Result<ValidatedSubtreeNode, ValidationError> {
            guard depth <= Self.maxDepth else {
                return .failure(ValidationError(message: "max depth \(Self.maxDepth) exceeded"))
            }
            guard let nid = obj["id"]?.stringValue, !nid.isEmpty else {
                return .failure(ValidationError(message: "node missing id"))
            }
            if let expectedId, nid != expectedId {
                return .failure(ValidationError(message: "add id '\(expectedId)' does not match node.id '\(nid)'"))
            }
            guard nodes[nid] == nil, !seenIds.contains(nid) else {
                return .failure(ValidationError(message: "duplicate node id '\(nid)'"))
            }
            // A kind cterm does not draw (omp adds new ones, e.g. `chart` in the model picker) is kept
            // and drawn by the renderer's fallback: rejecting it would drop the whole `add` — the
            // picker, tool or prompt around it — and every later op anchored on its ids.
            guard let kind = obj["k"]?.stringValue, !kind.isEmpty else {
                return .failure(ValidationError(message: "node '\(nid)' missing kind"))
            }
            addedCount += 1
            guard nodes.count + addedCount <= Self.maxNodes else {
                return .failure(ValidationError(message: "max node count \(Self.maxNodes) exceeded"))
            }
            seenIds.insert(nid)

            var cleanProps: [String: TspValue] = [:]
            if let rawProps = obj["p"]?.objectValue {
                for (k, v) in rawProps where !v.isNull {
                    cleanProps[k] = v
                }
            }

            var validatedChildren: [ValidatedSubtreeNode] = []
            var childKeys = Set<String>()
            if let rawChildren = obj["c"]?.arrayValue {
                for rawChild in rawChildren {
                    guard let childObj = rawChild.objectValue else {
                        return .failure(ValidationError(message: "child is not an object"))
                    }
                    switch validate(childObj, expectedId: nil, depth: depth + 1) {
                    case let .failure(err):
                        return .failure(err)
                    case let .success(childNode):
                        if let key = childNode.props["key"]?.stringValue {
                            if !childKeys.insert(key).inserted {
                                return .failure(ValidationError(message: "duplicate sibling key '\(key)'"))
                            }
                        }
                        validatedChildren.append(childNode)
                    }
                }
            }
            return .success(ValidatedSubtreeNode(
                id: nid,
                kind: kind,
                props: cleanProps,
                children: validatedChildren
            ))
        }

        let validated: ValidatedSubtreeNode
        switch validate(nodeObj, expectedId: id, depth: parentDepth + 1) {
        case let .failure(err):
            return err.message
        case let .success(v):
            validated = v
        }

        // Check duplicate sibling key against parent's existing children.
        if let newKey = validated.props["key"]?.stringValue {
            for siblingId in parent.children where nodes[siblingId]?.siblingKey == newKey {
                return "duplicate sibling key '\(newKey)'"
            }
        }

        // Commit validated subtree.
        let v = nextVersion()
        func insertSubtree(_ spec: ValidatedSubtreeNode, into pId: String, before: String?) {
            var initialProps = spec.props
            if spec.kind == "picker" {
                Self.mergePickerItemDeltas(into: &initialProps, from: spec.props)
            }
            let node = TspNode(
                id: spec.id,
                kind: spec.kind,
                props: initialProps,
                parentId: pId,
                version: v,
                nowMs: nowMs
            )
            nodes[spec.id] = node
            if Self.isAskRole(node.role) {
                askCardNodeIds.insert(spec.id)
            }
            totalEstimatedBytes += node.estimatedBytes
            if let parentNode = nodes[pId] {
                if let before, let idx = parentNode.children.firstIndex(of: before) {
                    parentNode.children.insert(spec.id, at: idx)
                } else {
                    parentNode.children.append(spec.id)
                }
            }
            for child in spec.children {
                insertSubtree(child, into: spec.id, before: nil)
            }
        }

        insertSubtree(validated, into: parentId, before: beforeId)
        touch(parentId, unsettle: true)
        return nil
    }

    private func applySet(args: [TspValue], nowMs: Double) -> String? {
        guard args.count >= 3,
              let id = args[1].stringValue,
              let patch = args[2].objectValue else {
            return "invalid set arguments"
        }
        guard let node = nodes[id] else {
            return "unknown node '\(id)'"
        }
        // Check duplicate sibling key if `key` is changing.
        if let newKey = patch["key"]?.stringValue,
           newKey != node.siblingKey,
           let parentId = node.parentId,
           let parent = nodes[parentId] {
            for siblingId in parent.children where siblingId != id && nodes[siblingId]?.siblingKey == newKey {
                return "duplicate sibling key '\(newKey)'"
            }
        }

        let oldBytes = node.estimatedBytes
        for (k, v) in patch where k != "itemsAdd" && k != "itemsDel" && k != "itemsRemove" {
            if v.isNull {
                node.props.removeValue(forKey: k)
            } else {
                node.props[k] = v
            }
        }
        if node.kind == "picker" {
            Self.mergePickerItemDeltas(into: &node.props, from: patch)
        } else {
            for k in ["itemsAdd", "itemsDel", "itemsRemove"] {
                if let v = patch[k] {
                    if v.isNull {
                        node.props.removeValue(forKey: k)
                    } else {
                        node.props[k] = v
                    }
                }
            }
        }
        if patch["role"] != nil {
            if Self.isAskRole(node.role) {
                askCardNodeIds.insert(id)
            } else {
                askCardNodeIds.remove(id)
            }
        }
        node.updateAgeStarts(from: patch, nowMs: nowMs)
        node.recomputeEstimatedBytes()
        totalEstimatedBytes += node.estimatedBytes - oldBytes
        touch(id, unsettle: true)
        return nil
    }

    /// Merges incremental picker item updates (`itemsAdd`, `itemsDel`, `itemsRemove`) into `props["items"]`
    /// so partial updates (e.g. role assignment chip changes) update existing rows in-place and append new ones.
    private static func mergePickerItemDeltas(into props: inout [String: TspValue], from patch: [String: TspValue]) {
        let added = patch["itemsAdd"]?.arrayValue
        let deleted = patch["itemsDel"]?.arrayValue ?? patch["itemsRemove"]?.arrayValue
        props.removeValue(forKey: "itemsAdd")
        props.removeValue(forKey: "itemsDel")
        props.removeValue(forKey: "itemsRemove")
        guard (added != nil && !(added!.isEmpty)) || (deleted != nil && !(deleted!.isEmpty)) else {
            return
        }

        var items = props["items"]?.arrayValue ?? []
        if let deleted, !deleted.isEmpty {
            let delIds = Set(deleted.compactMap(\.stringValue))
            if !delIds.isEmpty {
                items.removeAll { item in
                    guard let id = item["id"]?.stringValue else { return false }
                    return delIds.contains(id)
                }
            }
        }
        if let added, !added.isEmpty {
            var indexById: [String: Int] = [:]
            indexById.reserveCapacity(items.count)
            for (idx, item) in items.enumerated() {
                if let id = item["id"]?.stringValue {
                    indexById[id] = idx
                }
            }
            for item in added {
                if let id = item["id"]?.stringValue, let existingIdx = indexById[id] {
                    items[existingIdx] = item
                } else {
                    if let id = item["id"]?.stringValue {
                        indexById[id] = items.count
                    }
                    items.append(item)
                }
            }
        }
        props["items"] = .array(items)
    }

    private func applyText(args: [TspValue]) -> String? {
        guard args.count >= 4,
              let id = args[1].stringValue,
              let mode = args[2].stringValue,
              let str = args[3].stringValue else {
            return "invalid text arguments"
        }
        guard let node = nodes[id] else {
            return "unknown node '\(id)'"
        }
        guard Self.textKinds.contains(node.kind) else {
            return "text op not valid on kind '\(node.kind)'"
        }
        let oldBytes = node.estimatedBytes
        switch mode {
        case "append":
            let existing = node.props["text"]?.stringValue ?? ""
            node.props["text"] = .string(existing + str)
        case "replace":
            node.props["text"] = .string(str)
        default:
            return "unknown text mode '\(mode)'"
        }
        node.recomputeEstimatedBytes()
        totalEstimatedBytes += node.estimatedBytes - oldBytes
        touch(id, unsettle: true)
        return nil
    }

    private func applySplice(args: [TspValue]) -> String? {
        guard args.count >= 5,
              let id = args[1].stringValue,
              let at = args[2].intValue, at >= 0,
              let del = args[3].intValue, del >= 0,
              let insertStr = args[4].stringValue else {
            return "invalid splice arguments"
        }
        guard let node = nodes[id] else {
            return "unknown node '\(id)'"
        }
        guard Self.textKinds.contains(node.kind) else {
            return "splice op not valid on kind '\(node.kind)'"
        }
        let existing = node.props["text"]?.stringValue ?? ""
        let utf16 = existing.utf16
        let count = utf16.count
        guard at <= count, del <= count - at else {
            return "splice range \(at)..<\(at + del) out of bounds (utf16 len \(count))"
        }
        let startIdx = utf16.index(utf16.startIndex, offsetBy: at)
        let endIdx = utf16.index(startIdx, offsetBy: del)
        // Reject boundaries that split a UTF-16 surrogate pair (§5.2).
        if at > 0 && at < count {
            let unit = utf16[startIdx]
            if (0xDC00...0xDFFF).contains(unit) {
                return "splice start \(at) splits UTF-16 surrogate pair"
            }
        }
        let endOffset = at + del
        if endOffset > 0 && endOffset < count {
            let unit = utf16[endIdx]
            if (0xDC00...0xDFFF).contains(unit) {
                return "splice end \(endOffset) splits UTF-16 surrogate pair"
            }
        }
        guard let strStart = String.Index(startIdx, within: existing),
              let strEnd = String.Index(endIdx, within: existing) else {
            return "splice boundary splits Unicode scalar"
        }
        var updated = existing
        updated.replaceSubrange(strStart..<strEnd, with: insertStr)
        let oldBytes = node.estimatedBytes
        node.props["text"] = .string(updated)
        node.recomputeEstimatedBytes()
        totalEstimatedBytes += node.estimatedBytes - oldBytes
        touch(id, unsettle: true)
        return nil
    }

    private func maxSubtreeHeight(_ id: String) -> Int {
        guard let node = nodes[id] else { return 0 }
        var best = 0
        for childId in node.children {
            best = max(best, 1 + maxSubtreeHeight(childId))
        }
        return best
    }

    private func applyMove(args: [TspValue]) -> String? {
        guard args.count >= 4,
              let id = args[1].stringValue,
              let newParentId = args[2].stringValue else {
            return "invalid move arguments"
        }
        guard id != surfaceId else {
            return "cannot move root"
        }
        guard let node = nodes[id], let newParent = nodes[newParentId] else {
            return "unknown node or parent in move"
        }
        guard !isDescendant(newParentId, of: id) else {
            return "cannot move '\(id)' into its own descendant '\(newParentId)'"
        }
        let beforeId: String?
        if args[3].isNull {
            beforeId = nil
        } else if let b = args[3].stringValue {
            guard b != id else { return "move before cannot equal id" }
            guard newParent.children.contains(b) else {
                return "move before '\(b)' is not a child of '\(newParentId)'"
            }
            beforeId = b
        } else {
            return "invalid move before argument"
        }

        let newDepth = depth(of: newParentId) + 1 + maxSubtreeHeight(id)
        guard newDepth <= Self.maxDepth else {
            return "move exceeds max depth \(Self.maxDepth)"
        }

        if let key = node.siblingKey, newParentId != node.parentId {
            for siblingId in newParent.children where nodes[siblingId]?.siblingKey == key {
                return "duplicate sibling key '\(key)'"
            }
        }

        let oldParentId = node.parentId
        if let oldParentId, let oldParent = nodes[oldParentId] {
            oldParent.children.removeAll { $0 == id }
        }
        node.parentId = newParentId
        if let beforeId, let idx = newParent.children.firstIndex(of: beforeId) {
            newParent.children.insert(id, at: idx)
        } else {
            newParent.children.append(id)
        }

        if let oldParentId, oldParentId != newParentId {
            touch(oldParentId, unsettle: true)
        }
        touch(newParentId, unsettle: true)
        return nil
    }

    private func applyDel(args: [TspValue]) -> String? {
        guard args.count >= 2, let id = args[1].stringValue else {
            return "invalid del arguments"
        }
        guard id != surfaceId else {
            return "cannot delete root"
        }
        guard nodes[id] != nil else {
            return "unknown node '\(id)'"
        }
        removeSubtree(id)
        return nil
    }

    private func removeSubtree(_ id: String) {
        guard let node = nodes[id] else { return }
        let parentId = node.parentId
        if let parentId, let parent = nodes[parentId] {
            parent.children.removeAll { $0 == id }
        }
        var stack = [id]
        while let curId = stack.popLast() {
            guard let cur = nodes.removeValue(forKey: curId) else { continue }
            askCardNodeIds.remove(curId)
            totalEstimatedBytes -= cur.estimatedBytes
            if focusedId == curId {
                focusedId = nil
            }
            stack.append(contentsOf: cur.children)
        }
        if totalEstimatedBytes < 0 { totalEstimatedBytes = 0 }
        if let parentId {
            touch(parentId, unsettle: true)
        }
    }

    private func applySettle(args: [TspValue]) -> String? {
        guard args.count >= 2, let id = args[1].stringValue else {
            return "invalid settle arguments"
        }
        guard let node = nodes[id] else {
            return "unknown node '\(id)'"
        }
        node.settled = true
        return nil
    }

    private func applyFocus(args: [TspValue]) -> String? {
        guard args.count >= 2 else { return "invalid focus arguments" }
        if args[1].isNull {
            focusedId = nil
            return nil
        }
        guard let id = args[1].stringValue else { return "invalid focus id" }
        guard nodes[id] != nil else { return "unknown focus node '\(id)'" }
        focusedId = id
        return nil
    }

    private func applyReveal(args: [TspValue]) -> String? {
        guard args.count >= 2, let id = args[1].stringValue else {
            return "invalid reveal arguments"
        }
        guard nodes[id] != nil else { return "unknown reveal node '\(id)'" }
        let rawAlign = args.count >= 3 ? (args[2].stringValue ?? "nearest") : "nearest"
        let align = (rawAlign == "start" || rawAlign == "end" || rawAlign == "nearest") ? rawAlign : "nearest"
        pendingReveal = (id, align)
        return nil
    }

    private func applyScroll(args: [TspValue]) -> String? {
        guard args.count >= 3,
              let id = args[1].stringValue,
              let amount = args[2].stringValue else {
            return "invalid scroll arguments"
        }
        guard nodes[id] != nil else { return "unknown scroll node '\(id)'" }
        pendingScroll = (id, amount)
        return nil
    }
}

/// Shared Foundation-only searchable text and matching for in-surface find (used by both
/// macOS `TspSurfaceFind` and `cterm-mux` daemon search).
enum TspFindText {
    private static let wordJoiner = "\u{2060}"

    /// Leftmost-first, non-overlapping, case-insensitive occurrences of `query` in `text`, matched
    /// as if `text` had no word joiners (drawn paths carry them; see `TspTextFormatter.locationChip`).
    static func ranges(of query: String, in text: NSString) -> [NSRange] {
        guard !query.isEmpty, text.length > 0 else { return [] }
        guard text.range(of: wordJoiner, options: .literal).location != NSNotFound else {
            return plainRanges(of: query, in: text)
        }
        let joiner = (wordJoiner as NSString).character(at: 0)
        var units: [unichar] = []
        var origin: [Int] = []
        units.reserveCapacity(text.length)
        origin.reserveCapacity(text.length)
        for i in 0..<text.length {
            let unit = text.character(at: i)
            if unit != joiner {
                units.append(unit)
                origin.append(i)
            }
        }
        let stripped = NSString(characters: units, length: units.count)
        return plainRanges(of: query, in: stripped).map { range in
            let start = origin[range.location]
            return NSRange(location: start, length: origin[NSMaxRange(range) - 1] + 1 - start)
        }
    }

    private static func plainRanges(of query: String, in text: NSString) -> [NSRange] {
        var result: [NSRange] = []
        var searchStart = 0
        while searchStart < text.length {
            let found = text.range(
                of: query,
                options: [.caseInsensitive],
                range: NSRange(location: searchStart, length: text.length - searchStart)
            )
            guard found.location != NSNotFound, found.length > 0 else { break }
            result.append(found)
            searchStart = found.location + found.length
        }
        return result
    }

    static func count(of query: String, in text: String) -> Int {
        guard !query.isEmpty, !text.isEmpty else { return 0 }
        let ns = text as NSString
        var count = 0
        var searchStart = 0
        while searchStart < ns.length {
            let found = ns.range(
                of: query,
                options: [.caseInsensitive],
                range: NSRange(location: searchStart, length: ns.length - searchStart)
            )
            guard found.location != NSNotFound, found.length > 0 else { break }
            count += 1
            searchStart = found.location + found.length
        }
        return count
    }

    /// A node's own searchable text: primary text, span props, tool head fields and structured rows,
    /// joined by `\n` so no match spans two fields. Children are searched as their own nodes.
    static func searchableText(of node: TspNode, in doc: TspDocument) -> String {
        var parts: [String] = []
        func add(_ value: TspValue?) {
            if let text = value?.textValue, !text.isEmpty { parts.append(text) }
        }
        let props = node.props
        if node.kind == "diff", let hunks = props["hunks"]?.arrayValue {
            for hunk in hunks {
                for line in hunk["lines"]?.arrayValue ?? [] {
                    guard let raw = line.stringValue else { continue }
                    let first = raw.first
                    parts.append(first == "+" || first == "-" || first == " " ? String(raw.dropFirst()) : raw)
                }
            }
        } else {
            add(props["text"])
        }
        add(props["spans"])
        // A string `head` naming a child node is a reference, not text.
        if let head = props["head"], !(head.stringValue.map { doc.node($0) != nil } ?? false) {
            add(head)
        }
        add(props["label"])
        add(props["detail"])
        add(props["value"])
        switch node.kind {
        case "tool":
            for key in ["title", "target", "command", "intent", "meta"] { add(props[key]) }
        case "card", "section", "md":
            add(props["title"])
        case "agent":
            add(props["name"])
            add(props["task"])
            add(props["tool"]?["intent"])
        case "checklist":
            for phase in props["phases"]?.arrayValue ?? [] {
                add(phase["title"])
                for item in phase["items"]?.arrayValue ?? [] { add(item["text"]) }
            }
            for item in props["items"]?.arrayValue ?? [] { add(item["text"]) }
        case "json":
            // A string root is already searched as `value`.
            if props["value"]?.stringValue == nil {
                add(jsonInlineText(props["value"] ?? .null).map(TspValue.string))
            }
        case "kv":
            for item in props["items"]?.arrayValue ?? [] {
                add(item["k"])
                add(item["v"])
            }
        case "table":
            let cols = props["cols"]?.arrayValue ?? []
            for col in cols { add(col["head"]) }
            for row in props["rows"]?.arrayValue ?? [] {
                guard let cells = row["cells"] else { continue }
                if let byCol = cells.objectValue {
                    for col in cols {
                        guard let id = col["id"]?.stringValue else { continue }
                        add(cellText(byCol[id]))
                    }
                } else {
                    for cell in cells.arrayValue ?? [] { add(cellText(cell)) }
                }
            }
        default:
            break
        }
        // Ask/select options and generic labeled items.
        for key in ["options", "items"] where node.kind != "kv" && node.kind != "checklist" {
            for option in props[key]?.arrayValue ?? [] {
                if option.stringValue != nil {
                    add(option)
                } else {
                    add(option["label"])
                    add(option["detail"])
                }
            }
        }
        return parts.joined(separator: "\n")
    }

    private static func cellText(_ cell: TspValue?) -> TspValue? {
        guard let cell else { return nil }
        if cell.textValue != nil { return cell }
        if let text = cell["text"] { return text }
        if let badge = cell["badge"]?["text"] { return badge }
        if let button = cell["button"]?["text"] { return button }
        if case let .number(n) = cell { return .string(n.rounded() == n ? String(Int(n)) : String(n)) }
        return nil
    }

    private static func jsonInlineText(_ value: TspValue) -> String? {
        var out = ""
        appendJsonInline(value, to: &out)
        return out
    }

    private static func appendJsonInline(_ value: TspValue, to out: inout String) {
        switch value {
        case .object(let o):
            out += "{"
            for (i, key) in o.keys.sorted().enumerated() {
                if i > 0 { out += ", " }
                out += jsonKeyText(key) + ": "
                appendJsonInline(o[key] ?? .null, to: &out)
            }
            out += "}"
        case .array(let a):
            out += "["
            for (i, item) in a.enumerated() {
                if i > 0 { out += ", " }
                appendJsonInline(item, to: &out)
            }
            out += "]"
        case .string(let s):
            out += jsonQuoted(s)
        case .number(let n):
            if n.isFinite, n.rounded() == n, abs(n) < 1e15 {
                out += String(Int64(n))
            } else {
                out += String(n)
            }
        case .bool(let b):
            out += b ? "true" : "false"
        case .null:
            out += "null"
        }
    }

    private static func jsonQuoted(_ s: String) -> String {
        var out = "\""
        for ch in s {
            switch ch {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            case "\r": out += "\\r"
            default: out.append(ch)
            }
        }
        return out + "\""
    }

    private static func jsonKeyText(_ key: String) -> String {
        let bare = !key.isEmpty && key.first.map { $0.isLetter || $0 == "_" || $0 == "$" } == true
            && key.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" }
        return bare ? key : jsonQuoted(key)
    }
}
