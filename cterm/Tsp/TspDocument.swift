import Foundation

/// Validation / op failure emitted back as `{"ev":"error",...}` per TSP v1 §5.2.
struct TspFrameError: Equatable, Sendable {
    let opIndex: Int?
    let message: String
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
        if let age = patch["age"]?.numberValue {
            ageStarts["age"] = nowMs - age
        } else if patch["age"]?.isNull == true {
            ageStarts.removeValue(forKey: "age")
        }
        // Nested age paths used by `agent` kind (§5.4).
        for nestedKey in ["stats", "tool", "retry"] {
            if let nested = patch[nestedKey]?.objectValue {
                if let age = nested["age"]?.numberValue {
                    ageStarts["\(nestedKey).age"] = nowMs - age
                } else if nested["age"]?.isNull == true {
                    ageStarts.removeValue(forKey: "\(nestedKey).age")
                }
            } else if patch[nestedKey]?.isNull == true {
                ageStarts.removeValue(forKey: "\(nestedKey).age")
            }
        }
    }

    func displayedAgeMs(key: String = "age", nowMs: Double) -> Double? {
        guard let start = ageStarts[key] else { return nil }
        return nowMs - start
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
        "text", "md", "code", "ansi", "math", "editor", "input", "shimmer", "el",
    ]

    let surfaceId: String
    private(set) var nodes: [String: TspNode] = [:]
    private(set) var versionClock: UInt64 = 1
    private(set) var totalEstimatedBytes: Int = 0
    private(set) var focusedId: String?
    private(set) var suspended: Bool = false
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
    var mainNode: TspNode? { nodes["main"] }
    var dockNode: TspNode? { nodes["dock"] }
    var layerNode: TspNode? { nodes["layer"] }

    func node(_ id: String) -> TspNode? {
        nodes[id]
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

    /// Apply all ops in a frame sequentially; invalid ops are skipped with per-op errors (§5.2).
    func applyFrame(
        ops: [TspValue],
        allowedKinds: Set<String>,
        nowMs: Double = ProcessInfo.processInfo.systemUptime * 1000
    ) -> [TspFrameError] {
        var errors: [TspFrameError] = []
        for (idx, rawOp) in ops.enumerated() {
            guard let arr = rawOp.arrayValue, let opName = arr.first?.stringValue else {
                errors.append(TspFrameError(opIndex: idx, message: "malformed op"))
                continue
            }
            if let err = applyOp(opName, args: arr, allowedKinds: allowedKinds, nowMs: nowMs) {
                errors.append(TspFrameError(opIndex: idx, message: err))
            }
        }
        return errors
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

    private func applyOp(
        _ name: String,
        args: [TspValue],
        allowedKinds: Set<String>,
        nowMs: Double
    ) -> String? {
        switch name {
        case "add":
            return applyAdd(args: args, allowedKinds: allowedKinds, nowMs: nowMs)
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

    private func applyAdd(args: [TspValue], allowedKinds: Set<String>, nowMs: Double) -> String? {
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
            guard let kind = obj["k"]?.stringValue, allowedKinds.contains(kind) else {
                return .failure(ValidationError(message: "unknown kind '\(obj["k"]?.stringValue ?? "")'"))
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
            let node = TspNode(
                id: spec.id,
                kind: spec.kind,
                props: spec.props,
                parentId: pId,
                version: v,
                nowMs: nowMs
            )
            nodes[spec.id] = node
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
        for (k, v) in patch {
            if v.isNull {
                node.props.removeValue(forKey: k)
            } else {
                node.props[k] = v
            }
        }
        node.updateAgeStarts(from: patch, nowMs: nowMs)
        node.recomputeEstimatedBytes()
        totalEstimatedBytes += node.estimatedBytes - oldBytes
        touch(id, unsettle: true)
        return nil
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
