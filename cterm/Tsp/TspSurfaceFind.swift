import AppKit

/// One find match: occurrence `nth` (from 0) of the query in node `nodeId`'s searchable text.
struct TspFindHit: Equatable {
    let nodeId: String
    let nth: Int
}

/// Searchable text and matching for in-surface find.
enum TspFindText {
    /// Leftmost-first, non-overlapping, case-insensitive occurrences of `query` in `text`, matched
    /// as if `text` had no word joiners (drawn paths carry them; see `TspTextFormatter.locationChip`).
    static func ranges(of query: String, in text: NSString) -> [NSRange] {
        guard !query.isEmpty, text.length > 0 else { return [] }
        guard text.range(of: TspTextFormatter.wordJoiner, options: .literal).location != NSNotFound else {
            return plainRanges(of: query, in: text)
        }
        // Match in the text without joiners, then map each match back onto `text`.
        let joiner = (TspTextFormatter.wordJoiner as NSString).character(at: 0)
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
                add(TspJsonView.inlineText(props["value"] ?? .null).map(TspValue.string))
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
}

/// A rendered text element carrying find marks: a label's attributed background, or a text view's
/// rendering attribute. Restorable without touching text someone else replaced meanwhile.
@MainActor
final class TspFindMark {
    weak var field: NSTextField?
    weak var textView: NSTextView?
    let original: NSAttributedString?
    let ranges: [NSRange]
    var strongIndex: Int?

    init(field: NSTextField, ranges: [NSRange]) {
        self.field = field
        self.original = field.attributedStringValue
        self.ranges = ranges
    }

    init(textView: NSTextView, ranges: [NSRange]) {
        self.textView = textView
        self.original = nil
        self.ranges = ranges
    }

    var view: NSView? { field ?? textView }

    func apply() {
        if let field, let original {
            guard field.stringValue == original.string else { return }
            let marked = NSMutableAttributedString(attributedString: original)
            for (i, range) in ranges.enumerated() where NSMaxRange(range) <= marked.length {
                marked.addAttribute(.backgroundColor, value: i == strongIndex ? TspFindStyle.current : TspFindStyle.other, range: range)
            }
            field.attributedStringValue = marked
        } else if let textView {
            clearTextView(textView)
            for (i, range) in ranges.enumerated() {
                Self.setBackground(i == strongIndex ? TspFindStyle.current : TspFindStyle.other, range: range, in: textView)
            }
        }
    }

    func restore() {
        if let field, let original {
            if field.stringValue == original.string {
                field.attributedStringValue = original
            }
        } else if let textView {
            clearTextView(textView)
        }
    }

    private func clearTextView(_ textView: NSTextView) {
        let length = (textView.string as NSString).length
        if let tlm = textView.textLayoutManager {
            tlm.removeRenderingAttribute(.backgroundColor, for: tlm.documentRange)
        } else if let lm = textView.layoutManager {
            lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: length))
        }
    }

    private static func setBackground(_ color: NSColor, range: NSRange, in textView: NSTextView) {
        if let tlm = textView.textLayoutManager {
            guard let textRange = textRange(range, in: tlm) else { return }
            tlm.addRenderingAttribute(.backgroundColor, value: color, for: textRange)
        } else if let lm = textView.layoutManager {
            lm.addTemporaryAttribute(.backgroundColor, value: color, forCharacterRange: range)
        }
    }

    static func textRange(_ range: NSRange, in tlm: NSTextLayoutManager) -> NSTextRange? {
        guard let content = tlm.textContentManager,
              let start = content.location(content.documentRange.location, offsetBy: range.location),
              let end = content.location(start, offsetBy: range.length) else { return nil }
        return NSTextRange(location: start, end: end)
    }

    /// The strong range's rect in `target`'s coordinates (falls back to the whole element).
    func strongRect(in target: NSView) -> NSRect? {
        guard let view, let strongIndex, ranges.indices.contains(strongIndex) else { return nil }
        let range = ranges[strongIndex]
        var local = view.bounds
        if let textView {
            if let tlm = textView.textLayoutManager, let textRange = Self.textRange(range, in: tlm) {
                var union = NSRect.null
                tlm.ensureLayout(for: textRange)
                tlm.enumerateTextSegments(in: textRange, type: .standard, options: []) { _, frame, _, _ in
                    union = union.union(frame)
                    return true
                }
                if !union.isNull {
                    let origin = textView.textContainerOrigin
                    local = union.offsetBy(dx: origin.x, dy: origin.y)
                }
            } else if let lm = textView.layoutManager, let container = textView.textContainer {
                let glyphs = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                let origin = textView.textContainerOrigin
                local = lm.boundingRect(forGlyphRange: glyphs, in: container).offsetBy(dx: origin.x, dy: origin.y)
            }
        } else if let field, let cell = field.cell {
            // Lay the label's text out at its drawn width to find the match's line.
            let title = cell.titleRect(forBounds: field.bounds)
            let storage = NSTextStorage(attributedString: field.attributedStringValue)
            let manager = NSLayoutManager()
            let container = NSTextContainer(size: NSSize(width: max(1, title.width), height: .greatestFiniteMagnitude))
            container.lineFragmentPadding = 2
            manager.addTextContainer(container)
            storage.addLayoutManager(manager)
            let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let line = manager.boundingRect(forGlyphRange: glyphs, in: container)
            let used = manager.usedRect(for: container)
            if used.height > 0, title.height > 0 {
                let scale = min(1, title.height / used.height)
                let topDown = NSRect(
                    x: title.minX + line.minX,
                    y: line.minY * scale,
                    width: line.width,
                    height: min(line.height, title.height)
                )
                local = field.isFlipped
                    ? topDown.offsetBy(dx: 0, dy: title.minY)
                    : NSRect(x: topDown.minX, y: title.maxY - topDown.maxY, width: topDown.width, height: topDown.height)
            }
        }
        return view.convert(local, to: target)
    }
}

enum TspFindStyle {
    /// Current match: amber plate.
    static let current = NSColor(srgbRed: 245 / 255, green: 177 / 255, blue: 61 / 255, alpha: 0.7)
    /// Every other visible match: a softer plate.
    static let other = NSColor(srgbRed: 245 / 255, green: 177 / 255, blue: 61 / 255, alpha: 0.2)
}

/// Find state of one `TspSurfaceView` while its search bar is open.
@MainActor
final class TspFindState {
    struct TextEntry {
        var version: UInt64
        var text: String
        var countQuery: String
        var count: Int
    }

    struct RootMarks {
        weak var view: NSView?
        var marks: [TspFindMark]
    }

    var isActive = false
    var query = ""
    var hits: [TspFindHit] = []
    var index: Int?
    var pendingQuery: String?
    var pendingWork: DispatchWorkItem?
    var textCache: [String: TextEntry] = [:]
    var cacheSurfaceKey = ""
    var hitsMainVersion: UInt64 = 0
    var hitsQuery = ""
    /// Marks per top-level `main` item, keyed by its node id.
    var roots: [String: RootMarks] = [:]
    weak var strongMark: TspFindMark?
    /// Fallback scroll target when the current match has no drawn occurrence.
    weak var strongView: NSView?

    var currentHit: TspFindHit? {
        guard let index, hits.indices.contains(index) else { return nil }
        return hits[index]
    }
}

extension TspSurfaceView {
    var isFindActive: Bool { findState.isActive }
    var findHitCount: Int { findState.hits.count }
    var findSelectedIndex: Int? { findState.index }

    /// Searches the active surface's `main` region for `query` (debounced while typing).
    func updateFind(query: String) {
        let state = findState
        state.isActive = true
        state.pendingWork?.cancel()
        state.pendingWork = nil
        state.pendingQuery = nil
        if query.isEmpty {
            runFind(query: "")
            return
        }
        state.pendingQuery = query
        let work = DispatchWorkItem { [weak self] in
            guard let self, let pending = self.findState.pendingQuery else { return }
            self.findState.pendingQuery = nil
            self.findState.pendingWork = nil
            self.runFind(query: pending)
        }
        state.pendingWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (query.count < 3 ? 0.15 : 0.06), execute: work)
    }

    /// Runs a pending debounced query now.
    func flushPendingFind() {
        let state = findState
        guard let pending = state.pendingQuery else { return }
        state.pendingWork?.cancel()
        state.pendingWork = nil
        state.pendingQuery = nil
        runFind(query: pending)
    }

    /// Searches synchronously; selects the newest match.
    func runFind(query: String) {
        let state = findState
        state.isActive = true
        state.query = query
        recomputeFindHits(force: true)
        state.index = state.hits.isEmpty ? nil : state.hits.count - 1
        clearFindMarks()
        focusCurrentFindHit()
        reportFind()
    }

    /// Steps to the older (`back`) or newer match, wrapping around.
    func stepFind(back: Bool) {
        flushPendingFind()
        let state = findState
        guard state.isActive, !state.query.isEmpty else { return }
        recomputeFindHits(force: false)
        let n = state.hits.count
        guard n > 0 else {
            state.index = nil
            reportFind()
            return
        }
        let current = state.index ?? (back ? 0 : n - 1)
        state.index = back ? (current + n - 1) % n : (current + 1) % n
        focusCurrentFindHit()
        reportFind()
    }

    /// Closes find: clears every mark. Folds find opened stay open.
    func endFind() {
        let state = findState
        state.pendingWork?.cancel()
        state.pendingWork = nil
        state.pendingQuery = nil
        clearFindMarks()
        state.isActive = false
        state.hits = []
        state.index = nil
        state.query = ""
        state.hitsQuery = ""
        state.textCache.removeAll()
    }

    /// Keeps hits and marks current after a render while find is open.
    func findDidRender(mainChanged: Bool) {
        let state = findState
        guard state.isActive, !state.query.isEmpty else { return }
        let before = state.hits.count
        let beforeIndex = state.index
        recomputeFindHits(force: false)
        if state.hits.count != before || state.index != beforeIndex {
            reportFind()
        }
        if mainChanged {
            applyFindMarks()
        }
    }

    private func reportFind() {
        let state = findState
        if state.query.isEmpty {
            onFindResultsChanged?(nil, nil)
        } else {
            onFindResultsChanged?(state.hits.count, state.index)
        }
    }

    /// Rewalks `main` when its subtree or the query changed, keeping the current match by identity.
    private func recomputeFindHits(force: Bool) {
        let state = findState
        guard let surface = session.activeSurface, let main = surface.document.mainNode else {
            state.hits = []
            state.index = nil
            return
        }
        let doc = surface.document
        let surfaceKey = "\(surface.id)#\(surface.incarnation)"
        if surfaceKey != state.cacheSurfaceKey {
            state.cacheSurfaceKey = surfaceKey
            state.textCache.removeAll()
        } else if !force, state.hitsQuery == state.query, state.hitsMainVersion == main.subtreeVersion {
            return
        }
        let previous = state.currentHit
        let query = state.query
        var hits: [TspFindHit] = []
        var visited = 0
        if !query.isEmpty {
            var stack: [String] = main.children.reversed()
            while let id = stack.popLast() {
                guard let node = doc.node(id), !node.isHidden else { continue }
                visited += 1
                var entry: TspFindState.TextEntry
                if let cached = state.textCache[id], cached.version == node.version {
                    entry = cached
                } else {
                    entry = .init(version: node.version, text: TspFindText.searchableText(of: node, in: doc), countQuery: "", count: 0)
                }
                if entry.countQuery != query {
                    entry.countQuery = query
                    entry.count = TspFindText.count(of: query, in: entry.text)
                }
                state.textCache[id] = entry
                for nth in 0..<entry.count {
                    hits.append(TspFindHit(nodeId: id, nth: nth))
                }
                stack.append(contentsOf: node.children.reversed())
            }
        }
        if state.textCache.count > visited * 2 + 64 {
            state.textCache = state.textCache.filter { doc.node($0.key) != nil }
        }
        state.hits = hits
        state.hitsQuery = query
        state.hitsMainVersion = main.subtreeVersion
        if let previous, let kept = hits.firstIndex(of: previous) {
            state.index = kept
        } else if let index = state.index {
            state.index = hits.isEmpty ? nil : min(index, hits.count - 1)
        }
    }

    /// Unfolds the current match's folded ancestors, marks it, and scrolls it into view.
    private func focusCurrentFindHit() {
        let state = findState
        guard let hit = state.currentHit, let surface = session.activeSurface else {
            applyFindMarks()
            return
        }
        if revealFindHit(hit, in: surface.document) || isRenderScheduled {
            renderNow() // re-marks through `findDidRender`
        }
        applyFindMarks()
        scrollToCurrentFindMark()
    }

    /// Opens every folded `tool`/`card`/`section`/`agent`/compaction ancestor of `hit` locally.
    @discardableResult
    func revealFindHit(_ hit: TspFindHit, in doc: TspDocument) -> Bool {
        var changed = false
        var cursor = doc.node(hit.nodeId)?.parentId.flatMap { doc.node($0) }
        while let node = cursor, node.id != "main" {
            let folded = isCompactionNode(node, in: doc)
                ? session.effectiveCollapsed(node: node, defaultValue: node.props["collapsed"]?.boolValue ?? true)
                : isFoldCollapsed(node)
            if folded {
                session.revealFold(node: node)
                changed = true
            }
            cursor = node.parentId.flatMap { doc.node($0) }
        }
        return changed
    }

    func clearFindMarks() {
        let state = findState
        for root in state.roots.values {
            for mark in root.marks { mark.restore() }
        }
        state.roots.removeAll()
        state.strongMark = nil
        state.strongView = nil
    }

    /// Marks every drawn occurrence in `main` items not yet marked (rebuilt items get fresh marks),
    /// then moves the strong mark to the current match.
    private func applyFindMarks() {
        let state = findState
        guard state.isActive, !state.query.isEmpty, !state.hits.isEmpty else {
            clearFindMarks()
            return
        }
        let query = state.query
        // Drop marks of items that left or were rebuilt.
        for (id, root) in state.roots {
            if root.view == nil || mainItemCache[id]?.view !== root.view {
                root.marks.forEach { $0.restore() }
                state.roots.removeValue(forKey: id)
            }
        }
        for (id, item) in mainItemCache where state.roots[id] == nil {
            var marks: [TspFindMark] = []
            collectFindMarks(in: item.view, query: query, into: &marks)
            marks.forEach { $0.apply() }
            state.roots[id] = TspFindState.RootMarks(view: item.view, marks: marks)
        }
        updateStrongFindMark()
    }

    private func collectFindMarks(in view: NSView, query: String, into marks: inout [TspFindMark]) {
        guard !view.isHidden else { return }
        if let field = view as? NSTextField {
            guard field.currentEditor() == nil else { return }
            let ranges = TspFindText.ranges(of: query, in: field.stringValue as NSString)
            if !ranges.isEmpty { marks.append(TspFindMark(field: field, ranges: ranges)) }
            return
        }
        if let textView = view as? NSTextView {
            let ranges = TspFindText.ranges(of: query, in: textView.string as NSString)
            if !ranges.isEmpty { marks.append(TspFindMark(textView: textView, ranges: ranges)) }
            return
        }
        for sub in view.subviews {
            collectFindMarks(in: sub, query: query, into: &marks)
        }
    }

    /// Picks the drawn occurrence of the current match inside the nearest rendered view of its node
    /// (the k-th drawn occurrence there, k = the match's rank among hits in that subtree, clamped).
    private func updateStrongFindMark() {
        let state = findState
        if let old = state.strongMark {
            old.strongIndex = nil
            old.apply()
        }
        state.strongMark = nil
        state.strongView = nil
        guard let hit = state.currentHit, let index = state.index,
              let doc = session.activeSurface?.document else { return }
        var chain: [String] = []
        var cursor = doc.node(hit.nodeId)
        while let node = cursor, node.id != "main" {
            chain.append(node.id)
            cursor = node.parentId.flatMap { doc.node($0) }
        }
        guard let rootId = chain.last, let rootView = mainItemCache[rootId]?.view else { return }
        attachMainItem(id: rootId)
        var viewsById: [String: NSView] = [:]
        let wanted = Set(chain.map { "tsp:\($0)" })
        func collect(_ view: NSView) {
            guard !view.isHidden else { return }
            if let raw = view.identifier?.rawValue, wanted.contains(raw), viewsById[raw] == nil {
                viewsById[raw] = view
            }
            if view is NSTextField || view is NSTextView { return }
            view.subviews.forEach(collect)
        }
        collect(rootView)
        guard let anchorId = chain.first(where: { viewsById["tsp:\($0)"] != nil }),
              let anchorView = viewsById["tsp:\(anchorId)"] else {
            state.strongView = rootView
            return
        }
        state.strongView = anchorView
        var first = index
        while first > 0 {
            let prev = state.hits[first - 1].nodeId
            guard prev == anchorId || doc.isDescendant(prev, of: anchorId) else { break }
            first -= 1
        }
        let rank = index - first
        let marks = (state.roots[rootId]?.marks ?? []).filter { mark in
            guard let view = mark.view else { return false }
            return view === anchorView || view.isDescendant(of: anchorView)
        }
        let total = marks.reduce(0) { $0 + $1.ranges.count }
        guard total > 0 else { return }
        var remaining = min(rank, total - 1)
        for mark in marks {
            if remaining < mark.ranges.count {
                mark.strongIndex = remaining
                mark.apply()
                state.strongMark = mark
                return
            }
            remaining -= mark.ranges.count
        }
    }

    /// Brings the current match to a third down the viewport when it is not comfortably visible.
    private func scrollToCurrentFindMark() {
        let state = findState
        let target: NSRect
        if let mark = state.strongMark, let rect = mark.strongRect(in: mainContentView) {
            target = rect
        } else if let view = state.strongView, view.window != nil || view.superview != nil {
            let rect = view.convert(view.bounds, to: mainContentView)
            target = NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: min(rect.height, 24))
        } else {
            return
        }
        let clip = mainScrollView.contentView
        let visible = clip.bounds
        let margin: CGFloat = 24
        if target.minY >= visible.minY + margin, target.maxY <= visible.maxY - margin { return }
        let maxY = max(0, mainContentView.frame.height - visible.height)
        let y = min(max(0, target.midY - visible.height / 3), maxY)
        clip.scroll(to: NSPoint(x: visible.origin.x, y: y))
        mainScrollView.reflectScrolledClipView(clip)
    }
}
