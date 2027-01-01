import AppKit

// MARK: - View-local state (eventless disclosures, the todo popover, floating toasts)

/// State the agent/HUD/thinking/toast renderers keep on the view: local folds that send no wire
/// event (checklist phases, the reminder disclosure, thought steps), the todo popover and the
/// single floating toast slot.
@MainActor
final class TspAgentUiState {
    var phaseFolds: [String: Bool] = [:]
    var reminderOpen: Set<String> = []
    var stepOpen: [String: Bool] = [:]

    var hudPopover: NSPopover?
    var hudPopoverNodeId: String?
    weak var hudPopoverAnchor: NSView?
    var hudPopoverDelegate: TspPopoverCloseDelegate?
    var hudPopoverMouseMonitor: Any?
    var hudPopoverKeyMonitor: Any?
    var hudPopoverAppResignObserver: NSObjectProtocol?

    func removeHudPopoverMonitors() {
        if let m = hudPopoverMouseMonitor {
            NSEvent.removeMonitor(m)
            hudPopoverMouseMonitor = nil
        }
        if let m = hudPopoverKeyMonitor {
            NSEvent.removeMonitor(m)
            hudPopoverKeyMonitor = nil
        }
        if let o = hudPopoverAppResignObserver {
            NotificationCenter.default.removeObserver(o)
            hudPopoverAppResignObserver = nil
        }
    }

    var toastSurfaceKey: String?
    /// Last shown `(text, sub, tone, ttl, action, label)` per toast node id.
    var toastSeen: [String: String] = [:]
    var activeToastId: String?
    var activeToastProtected = false
    var toastView: NSView?
    var toastBottom: NSLayoutConstraint?
    var toastDismiss: DispatchWorkItem?

    // Scoped Agents Tray UI state (cleared on surface change/close; cleared with
    // preserveFocusCounter: true when the tray empties/hides on the same surface).
    var trayFocusCounter: Int = 0
    var trayPendingFocusHandoff: Bool = false
    var trayModeActive: Bool = false
    var trayFocusedRef: String?
    var traySelectedRefs: Set<String> = []
    var trayStripScrollX: CGFloat = 0
    var trayPeekScrollY: CGFloat = 0
    var trayPeekScrollRef: String?
    weak var trayStripScrollView: NSScrollView?
    weak var trayPeekScrollView: NSScrollView?
    weak var trayModeHintLabel: NSView?
    var trayCardViewsByRef: [String: TspTrayCardView] = [:]
    var trayCardDescriptors: [TspTrayCardDescriptor] = []
    var trayNodeId: String?
    var traySurfaceId: String?
    var trayBatchEnabled: Bool = false
    var trayPeekRef: String?
    var trayRenderedInCurrentDock: Bool = false

    func resetTrayState(preserveFocusCounter: Bool = false) {
        if !preserveFocusCounter {
            trayFocusCounter = 0
        }
        trayPendingFocusHandoff = false
        trayModeActive = false
        trayFocusedRef = nil
        traySelectedRefs.removeAll()
        trayStripScrollX = 0
        trayPeekScrollY = 0
        trayPeekScrollRef = nil
        trayStripScrollView = nil
        trayPeekScrollView = nil
        trayModeHintLabel = nil
        trayCardViewsByRef.removeAll()
        trayCardDescriptors.removeAll()
        trayNodeId = nil
        traySurfaceId = nil
        trayBatchEnabled = false
        trayPeekRef = nil
        trayRenderedInCurrentDock = false
    }
}

@MainActor
final class TspPopoverCloseDelegate: NSObject, NSPopoverDelegate {
    var onClose: (() -> Void)?
    func popoverDidClose(_ notification: Notification) { onClose?() }
}

/// The floating toast bubble: clicks pass through to the transcript except on its action button.
final class TspToastView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        var cursor: NSView? = hit
        while let view = cursor, view !== self {
            if view is TspInteractiveBox { return hit }
            cursor = view.superview
        }
        return nil
    }
}

/// Small vector glyphs: agent status shapes and checklist item marks.
final class TspGlyphView: NSView {
    enum Shape {
        case pulseDot, check, triangle, square, ring(CGFloat)
        case itemPending, itemActive, itemDone, itemDropped, itemBlocked
        case dot(CGFloat)
    }

    let shape: Shape
    let color: NSColor
    let side: CGFloat

    init(_ shape: Shape, color: NSColor, side: CGFloat = 14) {
        self.shape = shape
        self.color = color
        self.side = side
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: side),
            heightAnchor.constraint(equalToConstant: side),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: side, height: side) }
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets(top: 1.0, left: 0, bottom: 0, right: 0) }

    private func circle(_ d: CGFloat) -> NSRect {
        NSRect(x: bounds.midX - d / 2, y: bounds.midY - d / 2, width: d, height: d)
    }

    private func strokeCheck(center c: NSPoint, scale s: CGFloat, width: CGFloat, color: NSColor) {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: c.x - 3.2 * s, y: c.y + 0.2 * s))
        path.line(to: NSPoint(x: c.x - 0.9 * s, y: c.y + 2.5 * s))
        path.line(to: NSPoint(x: c.x + 3.4 * s, y: c.y - 2.6 * s))
        path.lineWidth = width
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        color.setStroke()
        path.stroke()
    }

    override func draw(_ dirtyRect: NSRect) {
        let c = NSPoint(x: bounds.midX, y: bounds.midY)
        switch shape {
        case .pulseDot:
            color.withAlphaComponent(0.18).setFill()
            NSBezierPath(ovalIn: circle(14)).fill()
            color.setFill()
            NSBezierPath(ovalIn: circle(8)).fill()
        case .check:
            strokeCheck(center: c, scale: 1.1, width: 1.6, color: color)
        case .triangle:
            let path = NSBezierPath()
            path.move(to: NSPoint(x: c.x, y: c.y - 4))
            path.line(to: NSPoint(x: c.x + 4.5, y: c.y + 3.5))
            path.line(to: NSPoint(x: c.x - 4.5, y: c.y + 3.5))
            path.close()
            color.setFill()
            path.fill()
        case .square:
            color.setFill()
            NSBezierPath(roundedRect: circle(7), xRadius: 1.5, yRadius: 1.5).fill()
        case let .ring(d):
            let path = NSBezierPath(ovalIn: circle(d).insetBy(dx: 0.75, dy: 0.75))
            path.lineWidth = 1.5
            color.setStroke()
            path.stroke()
        case let .dot(d):
            color.setFill()
            NSBezierPath(ovalIn: circle(d)).fill()
        case .itemPending:
            let path = NSBezierPath(ovalIn: circle(12).insetBy(dx: 0.75, dy: 0.75))
            path.lineWidth = 1.5
            color.setStroke()
            path.stroke()
        case .itemActive:
            let path = NSBezierPath(ovalIn: circle(12).insetBy(dx: 0.75, dy: 0.75))
            path.lineWidth = 1.5
            color.setStroke()
            path.stroke()
            color.setFill()
            NSBezierPath(ovalIn: circle(4)).fill()
        case .itemDone:
            color.setFill()
            NSBezierPath(ovalIn: circle(12)).fill()
            strokeCheck(center: c, scale: 0.85, width: 1.5, color: .white)
        case .itemDropped:
            let path = NSBezierPath()
            path.move(to: NSPoint(x: c.x - 4, y: c.y))
            path.line(to: NSPoint(x: c.x + 4, y: c.y))
            path.lineWidth = 1.5
            path.lineCapStyle = .round
            color.setStroke()
            path.stroke()
        case .itemBlocked:
            guard let base = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "blocked"),
                  let image = base.withSymbolConfiguration(.init(pointSize: 11, weight: .medium).applying(.init(paletteColors: [color])))
            else { return }
            let size = image.size
            image.draw(in: NSRect(x: c.x - size.width / 2, y: c.y - size.height / 2, width: size.width, height: size.height))
        }
    }
}

/// The checklist progress ring: a quiet track and a success arc for `done / total`.
final class TspProgressRingView: NSView {
    let fraction: CGFloat
    let diameter: CGFloat
    let arcColor: NSColor

    init(fraction: CGFloat, diameter: CGFloat = 14, arcColor: NSColor = TspPalette.success) {
        self.fraction = max(0, min(1, fraction))
        self.diameter = diameter
        self.arcColor = arcColor
        super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: diameter),
            heightAnchor.constraint(equalToConstant: diameter),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: diameter, height: diameter) }
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets(top: 1.5, left: 0, bottom: 0, right: 0) }

    override func draw(_ dirtyRect: NSRect) {
        let lineWidth: CGFloat = diameter >= 14 ? 2 : 1.6
        let rect = NSRect(x: (bounds.width - diameter) / 2, y: (bounds.height - diameter) / 2, width: diameter, height: diameter)
            .insetBy(dx: lineWidth / 2 + 0.5, dy: lineWidth / 2 + 0.5)
        let track = NSBezierPath(ovalIn: rect)
        track.lineWidth = lineWidth
        TspAskStyle.fillStrong.setStroke()
        track.stroke()
        guard fraction > 0 else { return }
        let arc = NSBezierPath()
        arc.appendArc(
            withCenter: NSPoint(x: rect.midX, y: rect.midY),
            radius: rect.width / 2,
            startAngle: -90,
            endAngle: -90 + 360 * fraction,
            clockwise: false
        )
        arc.lineWidth = lineWidth
        arc.lineCapStyle = .round
        arcColor.setStroke()
        arc.stroke()
    }
}

/// One thought step's gutter: the rail through it and its dot on the head's first line.
final class TspStepGutterView: NSView {
    let first: Bool
    let last: Bool
    let open: Bool
    static let width: CGFloat = 15
    static let dotY: CGFloat = 10

    init(first: Bool, last: Bool, open: Bool) {
        self.first = first
        self.last = last
        self.open = open
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: Self.width).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let x: CGFloat = 3.5
        let line = NSBezierPath()
        if !first {
            line.move(to: NSPoint(x: x, y: 0))
            line.line(to: NSPoint(x: x, y: Self.dotY))
        }
        if !last {
            line.move(to: NSPoint(x: x, y: Self.dotY))
            line.line(to: NSPoint(x: x, y: bounds.height))
        }
        line.lineWidth = 1
        TspPalette.muted.withAlphaComponent(0.45).setStroke()
        line.stroke()
        let d: CGFloat = open ? 7 : 5
        (open ? TspPalette.muted : TspPalette.dim).setFill()
        NSBezierPath(ovalIn: NSRect(x: x - d / 2, y: Self.dotY - d / 2, width: d, height: d)).fill()
    }
}

/// A job line's tree branch (`omp.hud.job.hook`): the trunk through the line and a stub across its
/// middle; the last line bends from its top into the stub instead (`├` / `└`).
final class TspJobHookView: NSView {
    let last: Bool
    static let width: CGFloat = 12
    static let bend: CGFloat = 6

    init(last: Bool) {
        self.last = last
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.width),
            heightAnchor.constraint(equalToConstant: TspSurfaceView.hudJobLineHeight),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let x: CGFloat = 0.5
        let midY = (bounds.height / 2).rounded(.down) + 0.5
        let path = NSBezierPath()
        if last {
            path.move(to: NSPoint(x: x, y: 0))
            path.line(to: NSPoint(x: x, y: midY - Self.bend))
            path.appendArc(
                withCenter: NSPoint(x: x + Self.bend, y: midY - Self.bend),
                radius: Self.bend,
                startAngle: 180,
                endAngle: 90,
                clockwise: true
            )
        } else {
            path.move(to: NSPoint(x: x, y: 0))
            path.line(to: NSPoint(x: x, y: bounds.height))
            path.move(to: NSPoint(x: x + 0.5, y: midY))
        }
        path.line(to: NSPoint(x: bounds.width, y: midY))
        path.lineWidth = 1
        TspPalette.dim.withAlphaComponent(0.55).setStroke()
        path.stroke()
    }
}

/// A job's state dot (`omp.hud.job.dot` / `.queued`): accent and breathing while it runs, a muted
/// ring while it waits.
final class TspJobDotView: NSView {
    let queued: Bool
    static let diameter: CGFloat = 6

    init(queued: Bool) {
        self.queued = queued
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = Self.diameter / 2
        if queued {
            layer?.borderWidth = 1
            layer?.borderColor = TspPalette.dim.cgColor
        } else {
            layer?.backgroundColor = TspPalette.accent.cgColor
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                let pulse = CABasicAnimation(keyPath: "opacity")
                pulse.fromValue = 1
                pulse.toValue = 0.4
                pulse.duration = 0.8
                pulse.autoreverses = true
                pulse.repeatCount = .infinity
                pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                layer?.add(pulse, forKey: "tsp.job.pulse")
            }
        }
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.diameter),
            heightAnchor.constraint(equalToConstant: Self.diameter),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// A job line's box: reports pointer enter/exit so the line's words light up (no fill, which
/// would cover the tree).
final class TspJobLineView: NSView {
    var onHover: ((Bool) -> Void)?
    var showsPointingHand = false
    private var hoverArea: NSTrackingArea?

    override var isFlipped: Bool { true }

    override func resetCursorRects() {
        super.resetCursorRects()
        if showsPointingHand {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }
}

// MARK: - Pure models (checklist progress, thought steps, compact numbers)

struct TspChecklistItemModel: Equatable {
    let id: String
    let text: TspValue?
    let status: String
    let note: TspValue?
}

struct TspChecklistPhaseModel: Equatable {
    let id: String
    let title: TspValue?
    let collapsed: Bool?
    let items: [TspChecklistItemModel]

    var titleText: String { title?.textValue ?? "" }
    var done: Int { items.filter { $0.status == "done" || $0.status == "dropped" }.count }
    var total: Int { items.count }
}

struct TspThinkingStep: Equatable {
    var head: Int
    var title: Bool
    var rest: [Int]
    var n: Int
}

struct TspThinkingRail: Equatable {
    var chunks: [String]
    var steps: [TspThinkingStep]
    var hidden: Set<Int>
}

extension TspSurfaceView {
    static let agentStatuses: Set<String> = ["pending", "running", "done", "failed", "aborted", "idle", "parked"]

    /// `950` → `950`, `19400` → `19K`, `1250000` → `1.2M`.
    static func compactCount(_ n: Double) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", n / 1_000_000) }
        if n >= 1000 { return String(format: "%.0fK", n / 1000) }
        return String(format: "%.0f", n)
    }

    static func formatAgentCost(_ cost: Double) -> String {
        cost < 0.01 ? "<$0.01" : String(format: "$%.2f", cost)
    }

    /// `anthropic/claude-opus-4-6` → `claude-opus-4-6`.
    static func shortModelName(_ model: String) -> String {
        model.split(separator: "/").last.map(String.init) ?? model
    }

    static func normalizedChecklistStatus(_ raw: String?) -> String {
        switch raw {
        case "done", "completed": return "done"
        case "active", "in_progress", "running": return "active"
        case "dropped", "cancelled", "skipped": return "dropped"
        case "blocked", "error", "failed": return "blocked"
        default: return "pending"
        }
    }

    /// The checklist's phases; a flat `items` list reads as one untitled phase.
    static func checklistPhases(_ node: TspNode) -> [TspChecklistPhaseModel] {
        func items(_ raw: [TspValue]) -> [TspChecklistItemModel] {
            raw.enumerated().map { index, item in
                TspChecklistItemModel(
                    id: item["id"]?.stringValue ?? "\(index)",
                    text: item["text"] ?? item["label"],
                    status: normalizedChecklistStatus(item["status"]?.stringValue),
                    note: item["note"]
                )
            }
        }
        if let flat = node.props["items"]?.arrayValue, !flat.isEmpty {
            return [TspChecklistPhaseModel(id: "", title: nil, collapsed: nil, items: items(flat))]
        }
        return (node.props["phases"]?.arrayValue ?? []).enumerated().map { index, phase in
            TspChecklistPhaseModel(
                id: phase["id"]?.stringValue ?? "\(index)",
                title: phase["title"],
                collapsed: phase["collapsed"]?.boolValue,
                items: items(phase["items"]?.arrayValue ?? [])
            )
        }
    }

    /// The HUD pill's text and progress: the first active item, else the first pending one.
    static func checklistHudSummary(_ phases: [TspChecklistPhaseModel]) -> (text: String, done: Int, total: Int) {
        let all = phases.flatMap(\.items)
        let done = phases.reduce(0) { $0 + $1.done }
        let total = all.count
        let text = all.first { $0.status == "active" }?.text?.textValue
            ?? all.first { $0.status == "pending" }?.text?.textValue
            ?? ((total > 0 && done == total) ? "All done" : "Todos")
        return (text, done, total)
    }

    static func checklistOpenItems(_ phases: [TspChecklistPhaseModel]) -> [TspChecklistItemModel] {
        phases.flatMap(\.items).filter { ["pending", "active", "blocked"].contains($0.status) }
    }

    // MARK: Thought steps

    /// Top-level markdown chunks: paragraphs and blocks split on blank lines outside code fences.
    static func thinkingChunks(_ text: String) -> [String] {
        var chunks: [String] = []
        var current: [Substring] = []
        var inFence = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence.toggle()
            }
            if trimmed.isEmpty && !inFence {
                if !current.isEmpty {
                    chunks.append(current.joined(separator: "\n"))
                    current.removeAll()
                }
                continue
            }
            current.append(line)
        }
        if !current.isEmpty { chunks.append(current.joined(separator: "\n")) }
        return chunks
    }

    private enum ThinkingLine { case title, prose, block }

    private static func classifyThinkingChunk(_ chunk: String, live: Bool) -> ThinkingLine {
        let t = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.contains("\n"), t.hasPrefix("**") {
            let inner = t.dropFirst(2)
            if t.count > 4, t.hasSuffix("**"), !inner.dropLast(2).contains("**"),
               !inner.dropLast(2).trimmingCharacters(in: .whitespaces).isEmpty {
                return .title
            }
            if live, !inner.contains("**") { return .title }
        }
        let first = t.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? t
        let blockPrefixes = ["```", "~~~", "- ", "* ", "+ ", ">", "|", "#", "    ", "\t", "$$"]
        if blockPrefixes.contains(where: { first.hasPrefix($0) }) { return .block }
        if let dot = first.firstIndex(where: { $0 == "." || $0 == ")" }),
           !first[..<dot].isEmpty, first[..<dot].allSatisfy(\.isNumber),
           first[first.index(after: dot)...].hasPrefix(" ") {
            return .block
        }
        return .prose
    }

    /// A step's words for repeat matching: trimmed, without `Still ` or a trailing `.`/`…`.
    static func thinkingSaid(_ s: String) -> String {
        var out = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if out.hasPrefix("Still "), !out.dropFirst(6).trimmingCharacters(in: .whitespaces).isEmpty {
            out = String(out.dropFirst(6))
        }
        while let last = out.last, last == "." || last == "…" { out.removeLast() }
        while let last = out.last, last.isWhitespace { out.removeLast() }
        return out
    }

    /// A prose chunk as shown: `Still writing x...` reads `Writing x...`.
    static func thinkingShown(_ chunk: String) -> String {
        let t = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("Still ") else { return chunk }
        let rest = t.dropFirst(6).trimmingCharacters(in: .whitespaces)
        guard let first = rest.first else { return chunk }
        return first.isASCII && first.isLowercase ? first.uppercased() + rest.dropFirst() : rest
    }

    private static func sameHead(_ a: String, _ b: String, prefix: Bool) -> Bool {
        guard let fa = a.first, let fb = b.first else { return a.isEmpty && b.isEmpty && !prefix }
        guard fa.lowercased() == fb.lowercased() else { return false }
        let ra = a.dropFirst(), rb = b.dropFirst()
        return prefix ? ra.hasPrefix(rb) : ra == rb
    }

    /// Groups a thought into steps: repeats fold into their step's count, blocks and a title's
    /// paragraphs attach to the step before them.
    static func thinkingRail(_ text: String, streaming: Bool) -> TspThinkingRail {
        let chunks = thinkingChunks(text)
        var steps: [TspThinkingStep] = []
        var hidden = Set<Int>()
        for (i, chunk) in chunks.enumerated() {
            let live = streaming && i == chunks.count - 1
            let line = classifyThinkingChunk(chunk, live: live)
            let leading = String(chunk.drop(while: { $0.isWhitespace }))
            if live && line == .prose && "Still ".hasPrefix(leading) {
                hidden.insert(i)
                continue
            }
            if let last = steps.indices.last, line != .block, steps[last].title == (line == .title) {
                let head = thinkingSaid(chunks[steps[last].head])
                let says = thinkingSaid(chunk)
                if sameHead(head, says, prefix: false) {
                    hidden.insert(i)
                    steps[last].n += 1
                    continue
                }
                if live && sameHead(head, says, prefix: true) {
                    hidden.insert(i)
                    continue
                }
            }
            if let last = steps.indices.last, line == .block || (line == .prose && steps[last].title) {
                steps[last].rest.append(i)
                continue
            }
            steps.append(TspThinkingStep(head: i, title: line == .title, rest: [], n: 1))
        }
        return TspThinkingRail(chunks: chunks, steps: steps, hidden: hidden)
    }

    // MARK: - Role routing

    /// Routes subagent, todo HUD, thinking, toast and error roles; nil for every other node.
    func buildAgentRole(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView? {
        guard let role = node.role else { return nil }
        if node.kind == "section" && role.hasPrefix("omp.thinking") {
            return buildThinking(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        }
        switch role {
        case "omp.hud.activity" where node.kind == "row":
            return buildHudActivity(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.hud.jobs" where node.kind == "col":
            return buildHudJobs(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.error" where node.kind == "card":
            return buildErrorCard(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.error.message" where node.kind == "text":
            return buildErrorMessage(node, sans: sans)
        case "omp.error.actions" where node.kind == "row":
            return buildErrorActions(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.error.action" where node.kind == "row":
            return buildErrorAction(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.assistant.rewound":
            return buildRewound(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.tray" where node.kind == "col":
            return buildTray(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.composer.to" where node.kind == "row":
            return buildComposerTo(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.fleet.receipt" where node.kind == "col":
            return buildFleetReceipt(node, doc: doc, surface: surface, sans: sans)
        case "omp.fleet.sent" where node.kind == "row":
            return buildFleetSent(node, doc: doc, sans: sans)
        default:
            return nil
        }
    }

    // MARK: - Fleet receipts (`omp.fleet.receipt`, `omp.fleet.sent`)

    /// Strips duration and cost segments (e.g. `31.0s`, `3m46s`, `$0.168`) from a `·`-separated
    /// `omp.fleet.receipt.meta` string, keeping non-timing diagnostics such as `exit 1` or `+12 −3`.
    static func filteredFleetReceiptMeta(_ raw: String) -> String {
        let parts = raw
            .components(separatedBy: "·")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let kept = parts.filter { part in
            if part.hasPrefix("$") || part.hasPrefix("<$") { return false }
            if Self.isFleetDurationToken(part) { return false }
            return true
        }
        return kept.joined(separator: " · ")
    }

    private static func isFleetDurationToken(_ token: String) -> Bool {
        var s = token[...]
        if s.hasPrefix("<") { s = s.dropFirst() }
        guard !s.isEmpty else { return false }
        var matchedUnit = false
        while !s.isEmpty {
            let numStart = s.startIndex
            var seenDigit = false
            var seenDot = false
            while let ch = s.first {
                if ch.isASCII && ch.isNumber {
                    seenDigit = true
                    s = s.dropFirst()
                } else if ch == "." && !seenDot {
                    seenDot = true
                    s = s.dropFirst()
                } else {
                    break
                }
            }
            guard seenDigit, s.startIndex > numStart else { return false }
            if s.hasPrefix("ms") {
                s = s.dropFirst(2)
                matchedUnit = true
            } else if let unit = s.first, unit == "s" || unit == "m" || unit == "h" || unit == "d" {
                s = s.dropFirst()
                matchedUnit = true
            } else {
                return false
            }
        }
        return matchedUnit
    }

    func buildFleetReceipt(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool
    ) -> NSView {
        let children = node.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        let headNode = children.first { $0.role == "omp.fleet.receipt.head" }
        let lineNode = children.first { $0.role == "omp.fleet.receipt.line" }
        let actsNode = children.first { $0.role == "omp.fleet.receipt.acts" }

        let headChildren = headNode?.children.compactMap { doc.node($0) }.filter { !$0.isHidden } ?? []
        let nameText = headChildren
            .first { $0.role == "omp.fleet.receipt.name" }
            .map { plainText(of: $0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        let verbText = headChildren
            .first { $0.role == "omp.fleet.receipt.verb" }
            .map { plainText(of: $0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        let rawMeta = headChildren
            .first { $0.role == "omp.fleet.receipt.meta" }
            .map { plainText(of: $0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        let filteredMeta = Self.filteredFleetReceiptMeta(rawMeta)

        let summaryText = lineNode
            .map { plainText(of: $0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        let hasSummary = !summaryText.isEmpty

        let status: String = {
            if let s = node.props["status"]?.stringValue, !s.isEmpty { return s }
            switch verbText.lowercased() {
            case "failed": return "failed"
            case "stopped": return "stopped"
            default: return "done"
            }
        }()

        let (glyph, verbColor, verbWeight, railColor): (TspGlyphView, NSColor, NSFont.Weight, NSColor) = {
            switch status {
            case "failed":
                return (
                    TspGlyphView(.triangle, color: TspPalette.error, side: 12),
                    TspPalette.error,
                    .medium,
                    TspPalette.error.withAlphaComponent(0.80)
                )
            case "stopped":
                return (
                    TspGlyphView(.square, color: TspPalette.warning, side: 12),
                    TspPalette.warning,
                    .medium,
                    TspPalette.warning.withAlphaComponent(0.75)
                )
            default:
                return (
                    TspGlyphView(.check, color: TspPalette.success, side: 12),
                    TspPalette.muted,
                    .regular,
                    TspPalette.success.withAlphaComponent(0.45)
                )
            }
        }()

        let headRow = agentStack(.horizontal, spacing: 6)
        headRow.addArrangedSubview(glyph)

        if !nameText.isEmpty {
            let nameColor: NSColor = (hasSummary || status == "failed") ? TspPalette.fg : TspPalette.muted
            let nameLbl = agentLabel(nameText, sans: sans, size: 12.5, weight: .medium, color: nameColor, compression: 250)
            nameLbl.lineBreakMode = .byTruncatingTail
            headRow.addArrangedSubview(TspLabelAlignment.inkCenteredWrapper(for: nameLbl))
        }

        if !verbText.isEmpty {
            let verbLbl = agentLabel(verbText, sans: sans, size: 12, weight: verbWeight, color: verbColor, compression: 600)
            headRow.addArrangedSubview(TspLabelAlignment.inkCenteredWrapper(for: verbLbl))
        }

        if !filteredMeta.isEmpty {
            let metaLbl = agentLabel(filteredMeta, sans: sans, size: 11.5, weight: .regular, color: TspPalette.dim, compression: 500)
            metaLbl.lineBreakMode = .byTruncatingTail
            headRow.addArrangedSubview(TspLabelAlignment.inkCenteredWrapper(for: metaLbl))
        }

        headRow.addArrangedSubview(agentFlexSpacer(minWidth: 8))

        if let actsNode {
            let buttons = actsNode.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
            for btn in buttons {
                guard let parsed = Self.parsedTrayButton(btn, in: doc), !parsed.label.isEmpty else { continue }
                let tone = parsed.tone ?? (btn.props["variant"]?.stringValue == "primary" ? "accent" : nil)
                let pill = makeTrayRailButton(
                    title: parsed.label,
                    tone: tone,
                    sans: sans,
                    enabled: parsed.enabled
                ) { [weak self] in
                    guard let act = parsed.action else { return }
                    self?.session.sendAction(surfaceId: surface.id, nodeId: parsed.nodeId, rawAction: act)
                }
                pill.identifier = NSUserInterfaceItemIdentifier("tsp:\(parsed.nodeId)")
                headRow.addArrangedSubview(pill)
            }
        }

        let bodyStack = agentStack(.vertical, spacing: 3)
        bodyStack.addArrangedSubview(headRow)
        headRow.widthAnchor.constraint(equalTo: bodyStack.widthAnchor).isActive = true

        if hasSummary {
            let summaryLbl = makeLabel(NSAttributedString(string: summaryText, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12, weight: .regular),
                .foregroundColor: TspPalette.muted,
            ]), selectable: false, wraps: false)
            summaryLbl.lineBreakMode = .byTruncatingTail
            summaryLbl.setContentCompressionResistancePriority(.init(100), for: .horizontal)
            bodyStack.addArrangedSubview(summaryLbl)
            summaryLbl.widthAnchor.constraint(equalTo: bodyStack.widthAnchor).isActive = true
        }

        let insideAssistant = isInsideAssistantTurn(node, in: doc)
        let hPad: CGFloat = insideAssistant ? 0 : 8

        let container = FlippedView()
        container.translatesAutoresizingMaskIntoConstraints = false

        let rail = NSView()
        rail.translatesAutoresizingMaskIntoConstraints = false
        rail.wantsLayer = true
        rail.layer?.backgroundColor = railColor.cgColor
        rail.layer?.cornerRadius = 1

        container.addSubview(rail)
        container.addSubview(bodyStack)

        NSLayoutConstraint.activate([
            rail.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: hPad),
            rail.widthAnchor.constraint(equalToConstant: 2),
            rail.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            rail.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -4),

            bodyStack.leadingAnchor.constraint(equalTo: rail.trailingAnchor, constant: 8),
            bodyStack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -hPad),
            bodyStack.topAnchor.constraint(equalTo: container.topAnchor, constant: 3),
            bodyStack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -3),
        ])
        return container
    }

    func buildFleetSent(
        _ node: TspNode,
        doc: TspDocument,
        sans: Bool
    ) -> NSView {
        let children = node.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        let toNode = children.first { $0.role == "omp.fleet.sent.to" }
        let msgNode = children.first { $0.id != toNode?.id }
        let toText = toNode.map { plainText(of: $0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        let msgText = msgNode.map { plainText(of: $0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""

        let attr = NSMutableAttributedString()
        let style = TspPalette.bodyParagraphStyle(lineSpacing: 3)
        if !toText.isEmpty {
            attr.append(NSAttributedString(string: "\(toText) ", attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12, weight: .regular),
                .foregroundColor: TspPalette.dim,
                .paragraphStyle: style,
            ]))
        }
        if !msgText.isEmpty {
            attr.append(NSAttributedString(string: msgText, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12, weight: .regular),
                .foregroundColor: TspAskStyle.secondaryText,
                .paragraphStyle: style,
            ]))
        }

        let insideAssistant = isInsideAssistantTurn(node, in: doc)
        let hPad: CGFloat = insideAssistant ? 0 : 8
        let wrap = FlippedView()
        wrap.translatesAutoresizingMaskIntoConstraints = false
        let lbl = makeLabel(attr, selectable: true, wraps: true)
        wrap.addSubview(lbl)
        NSLayoutConstraint.activate([
            lbl.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: hPad),
            lbl.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -hPad),
            lbl.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 2),
            lbl.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -2),
        ])
        return wrap
    }

    // MARK: - Shared helpers

    func agentStack(_ orientation: NSUserInterfaceLayoutOrientation, spacing: CGFloat) -> NSStackView {
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = orientation
        stack.spacing = spacing
        stack.alignment = orientation == .horizontal ? .centerY : .leading
        // A squeezed row truncates its low-priority labels (`…`) rather than clipping them.
        stack.setClippingResistancePriority(orientation == .horizontal ? .init(999) : .init(1), for: .horizontal)
        stack.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        stack.setHuggingPriority(orientation == .horizontal ? .init(740) : .required, for: .vertical)
        return stack
    }

    func agentLabel(
        _ text: String,
        sans: Bool,
        size: CGFloat = 12,
        weight: NSFont.Weight = .light,
        color: NSColor,
        compression: Float = 750
    ) -> NSTextField {
        let label = makeLabel(NSAttributedString(string: text, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: size, weight: weight),
            .foregroundColor: color,
        ]), selectable: false, wraps: false)
        label.setContentCompressionResistancePriority(.init(compression), for: .horizontal)
        label.setContentHuggingPriority(.required, for: .horizontal)
        return label
    }

    /// A prop that arrives as a string or as styled spans.
    func agentText(_ value: TspValue?, sans: Bool, size: CGFloat, color: NSColor, weight: NSFont.Weight = .light) -> NSAttributedString {
        if let spans = value?.arrayValue {
            return TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseSize: size, baseColor: color)
        }
        return NSAttributedString(string: value?.stringValue ?? "", attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: size, weight: weight),
            .foregroundColor: color,
        ])
    }

    func agentSymbol(_ symbol: String, size: CGFloat, color: NSColor, weight: NSFont.Weight = .regular) -> NSView? {
        guard let base = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) else { return nil }
        let view = TspAlignedIconView(image: base.withSymbolConfiguration(.init(pointSize: size, weight: weight)) ?? base)
        view.translatesAutoresizingMaskIntoConstraints = false
        view.contentTintColor = color
        view.setContentHuggingPriority(.required, for: .horizontal)
        view.setContentCompressionResistancePriority(.required, for: .horizontal)
        return view
    }

    func agentPill(_ text: String, tone: String?, sans: Bool) -> NSView {
        let label = agentLabel(
            text,
            sans: sans,
            size: 11,
            weight: .medium,
            color: tone.map { TspPalette.color(forTone: $0) } ?? TspAskStyle.secondaryText
        )
        return TspLabelAlignment.makePill(
            label: label,
            background: TspAskStyle.fill,
            cornerRadius: 4,
            horizontalPadding: 6,
            verticalPadding: 2,
            compression: 700
        )
    }

    func agentFlexSpacer(minWidth: CGFloat = 0) -> NSView {
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let zeroH = spacer.heightAnchor.constraint(equalToConstant: 0)
        zeroH.priority = .defaultLow
        zeroH.isActive = true
        if minWidth > 0 {
            spacer.widthAnchor.constraint(greaterThanOrEqualToConstant: minWidth).isActive = true
        }
        return spacer
    }

    func agentHairline() -> NSView {
        let line = NSView()
        line.translatesAutoresizingMaskIntoConstraints = false
        line.wantsLayer = true
        line.layer?.backgroundColor = TspAskStyle.hairline.cgColor
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return line
    }

    /// `content` indented behind a 1px left guide at `lineX`.
    func agentGuided(_ content: NSView, lineX: CGFloat, contentInset: CGFloat, top: CGFloat = 0, bottom: CGFloat = 0) -> NSView {
        let box = FlippedView()
        box.translatesAutoresizingMaskIntoConstraints = false
        let line = NSView()
        line.translatesAutoresizingMaskIntoConstraints = false
        line.wantsLayer = true
        line.layer?.backgroundColor = TspPalette.border.cgColor
        content.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(line)
        box.addSubview(content)
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: lineX),
            line.widthAnchor.constraint(equalToConstant: 1),
            line.topAnchor.constraint(equalTo: box.topAnchor, constant: top),
            line.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -bottom),
            content.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: contentInset),
            content.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            content.topAnchor.constraint(equalTo: box.topAnchor, constant: top),
            content.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -bottom),
        ])
        return box
    }

    func registerAgentClock(_ updater: @escaping (Int, Double) -> Void) {
        hasLiveClockNodes = true
        if isBuildingDock {
            dockHasLiveClockNodes = true
            dockLiveClockUpdaters.append(updater)
        } else if let rootId = currentMainRootChildId {
            mainHasLiveClockNodes = true
            mainLiveClockUpdaters[rootId, default: []].append(updater)
        }
    }

    /// Rebuilds the region holding `node` after an eventless local toggle.
    func refreshLocalDisclosure(_ node: TspNode, in doc: TspDocument) {
        if doc.isDescendant(node.id, of: "dock") {
            lastDockSubtreeVersion = 0
            lastDockStructuralSignature = ""
        } else {
            var cursor: TspNode? = node
            while let current = cursor, let parentId = current.parentId {
                if parentId == "main" {
                    mainItemCache.removeValue(forKey: current.id)
                    lastMainSubtreeVersion = 0
                    break
                }
                cursor = doc.node(parentId)
            }
        }
        scheduleRender()
    }

    // MARK: - Agent rows (`agent` kind)

    func buildAgent(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        let p = node.props
        let status = p["status"]?.stringValue.flatMap { Self.agentStatuses.contains($0) ? $0 : nil } ?? "pending"
        let collapsible = p["collapsible"]?.boolValue == true
        let collapsed = isFoldCollapsed(node)
        let indent = CGFloat(min(6, max(0, p["depth"]?.intValue ?? 0))) * 18

        let outer = agentStack(.vertical, spacing: 0)
        outer.edgeInsets = NSEdgeInsets(top: 0, left: indent, bottom: 0, right: 0)
        func append(_ view: NSView) {
            outer.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: outer.widthAnchor, constant: -indent).isActive = true
        }

        // Consecutive agent rows read as one list split by hairlines.
        if let parent = node.parentId.flatMap({ doc.node($0) }),
           let index = parent.children.firstIndex(of: node.id),
           let previous = parent.children[..<index].reversed().lazy.compactMap({ doc.node($0) }).first(where: { self.hasVisibleContent($0, in: doc) }),
           previous.kind == "agent" {
            append(agentHairline())
        }

        // Line 1: glyph, name, badges, task, then stats on the right.
        let row = agentStack(.horizontal, spacing: 8)
        let glyph = agentStatusGlyph(status)
        row.addArrangedSubview(glyph)
        row.setCustomSpacing(4, after: glyph)
        let name = agentLabel(p["name"]?.stringValue ?? "", sans: sans, size: 13, weight: .medium, color: TspPalette.fg, compression: 760)
        row.addArrangedSubview(name)
        if let kind = p["agent"]?.stringValue, !kind.isEmpty {
            row.addArrangedSubview(agentPill(kind, tone: nil, sans: sans))
        }
        for badge in p["badges"]?.arrayValue ?? [] {
            guard let text = badge["text"]?.stringValue, !text.isEmpty else { continue }
            row.addArrangedSubview(agentPill(text, tone: badge["tone"]?.stringValue, sans: sans))
        }
        let taskPlain = p["task"]?.textValue ?? ""
        if !taskPlain.isEmpty {
            let task = makeLabel(agentText(p["task"], sans: sans, size: 13, color: TspAskStyle.secondaryText), selectable: false, wraps: false)
            task.setContentCompressionResistancePriority(.init(150), for: .horizontal)
            task.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            row.addArrangedSubview(task)
        }
        row.addArrangedSubview(agentFlexSpacer(minWidth: 8))
        row.addArrangedSubview(buildAgentStats(node, status: status, sans: sans, nowMs: nowMs))

        let rowBox: NSView
        if collapsible {
            let box = TspInteractiveBox()
            box.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
            box.onClick = { [weak self] event in
                guard !event.modifierFlags.contains(.command) else { return }
                self?.toggleDisclosure(node.id, in: doc, surface: surface)
            }
            rowBox = box
        } else {
            rowBox = FlippedView()
        }
        rowBox.translatesAutoresizingMaskIntoConstraints = false
        rowBox.addSubview(row)
        NSLayoutConstraint.activate([
            rowBox.heightAnchor.constraint(greaterThanOrEqualToConstant: 26),
            row.leadingAnchor.constraint(equalTo: rowBox.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: rowBox.trailingAnchor),
            row.centerYAnchor.constraint(equalTo: rowBox.centerYAnchor),
            row.topAnchor.constraint(greaterThanOrEqualTo: rowBox.topAnchor, constant: 2),
        ])
        let hover = p["hovercard"]?["p"]?["text"]?.textValue ?? (p["hovercard"]?["p"]?["spans"]).flatMap { $0.textValue }
        if let tip = hover ?? (taskPlain.isEmpty ? nil : taskPlain) {
            if isBuildingDock { rowBox.toolTip = tip } else { rowBox.tspDynamicToolTip = tip }
        }
        append(rowBox)

        if let line2 = buildAgentNow(node, status: status, sans: sans, nowMs: nowMs) {
            append(askPadded(line2, NSEdgeInsets(top: -2, left: 18, bottom: 5, right: 0)))
        }

        if !collapsed {
            let kids = node.children.compactMap { doc.node($0) }.filter { hasVisibleContent($0, in: doc) }
            if !kids.isEmpty {
                let stack = agentStack(.vertical, spacing: 5)
                for child in kids {
                    let view = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                    stack.addArrangedSubview(view)
                    pinVerticalChildWidth(view, node: child, to: stack)
                }
                append(agentGuided(stack, lineX: 7, contentInset: 18, top: 0, bottom: 6))
            }
        }
        return outer
    }

    func agentStatusGlyph(_ status: String) -> NSView {
        let glyph: TspGlyphView
        switch status {
        case "running":
            glyph = TspGlyphView(.pulseDot, color: TspPalette.accent)
            glyph.wantsLayer = true
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                let pulse = CABasicAnimation(keyPath: "opacity")
                pulse.fromValue = 1
                pulse.toValue = 0.45
                pulse.duration = 0.8
                pulse.autoreverses = true
                pulse.repeatCount = .infinity
                pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                glyph.layer?.add(pulse, forKey: "pulse")
            }
        case "done": glyph = TspGlyphView(.check, color: TspPalette.success)
        case "failed": glyph = TspGlyphView(.triangle, color: TspPalette.error)
        case "aborted": glyph = TspGlyphView(.square, color: TspPalette.dim)
        default: glyph = TspGlyphView(.ring(8), color: TspPalette.dim)
        }
        return glyph
    }

    private func buildAgentStats(_ node: TspNode, status: String, sans: Bool, nowMs: Double) -> NSView {
        let p = node.props
        let stats = agentStack(.horizontal, spacing: 10)
        stats.setContentCompressionResistancePriority(.init(740), for: .horizontal)
        func statLabel(_ text: String, color: NSColor = TspPalette.muted) -> NSTextField {
            let label = makeLabel(NSAttributedString(string: text, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12, weight: .regular),
                .foregroundColor: color,
            ]), selectable: false, wraps: false)
            label.setContentCompressionResistancePriority(.init(740), for: .horizontal)
            label.setContentHuggingPriority(.required, for: .horizontal)
            return label
        }
        if let model = p["model"]?.stringValue, !model.isEmpty {
            let group = agentStack(.horizontal, spacing: 5)
            if let token = p["thinking"]?.stringValue {
                group.addArrangedSubview(TspGlyphView(.dot(6), color: TspPalette.tokenColor(token) ?? TspPalette.dim, side: 6))
            }
            group.addArrangedSubview(statLabel(Self.shortModelName(model), color: TspAskStyle.secondaryText))
            group.toolTip = model
            stats.addArrangedSubview(group)
        }
        let s = p["stats"]
        if let tools = s?["tools"]?.numberValue, tools > 0 {
            let group = agentStack(.horizontal, spacing: 3)
            if let icon = agentSymbol("wrench.adjustable", size: 10, color: TspPalette.muted) {
                group.addArrangedSubview(icon)
            }
            group.addArrangedSubview(statLabel(String(Int(tools))))
            group.toolTip = "\(Int(tools)) tool calls"
            stats.addArrangedSubview(group)
        }
        if let req = s?["requests"]?.numberValue, req > 0 {
            stats.addArrangedSubview(statLabel("\(Int(req)) req"))
        }
        if status == "running", let done = s?["done"]?.numberValue {
            let pct = (max(0, min(1, done)) * 100).rounded()
            let group = agentStack(.horizontal, spacing: 4)
            group.addArrangedSubview(TspProgressRingView(fraction: CGFloat(pct / 100), diameter: 12, arcColor: TspPalette.accent))
            group.addArrangedSubview(statLabel("\(Int(pct))%", color: TspAskStyle.secondaryText))
            group.toolTip = "~\(Int(pct))% done (agent's own estimate)"
            stats.addArrangedSubview(group)
        }
        if let rawContext = s?["context"]?.numberValue {
            let frac = max(0, min(1, rawContext > 1 ? rawContext / 100 : rawContext))
            let track = NSView()
            track.translatesAutoresizingMaskIntoConstraints = false
            track.wantsLayer = true
            track.layer?.backgroundColor = TspAskStyle.fillStrong.cgColor
            track.layer?.cornerRadius = 2
            let fill = NSView()
            fill.translatesAutoresizingMaskIntoConstraints = false
            fill.wantsLayer = true
            fill.layer?.cornerRadius = 2
            fill.layer?.backgroundColor = (frac >= 0.9 ? TspPalette.error : frac >= 0.75 ? TspPalette.warning : TspPalette.muted).cgColor
            track.addSubview(fill)
            NSLayoutConstraint.activate([
                track.widthAnchor.constraint(equalToConstant: 36),
                track.heightAnchor.constraint(equalToConstant: 4),
                fill.leadingAnchor.constraint(equalTo: track.leadingAnchor),
                fill.topAnchor.constraint(equalTo: track.topAnchor),
                fill.bottomAnchor.constraint(equalTo: track.bottomAnchor),
                fill.widthAnchor.constraint(equalToConstant: 36 * CGFloat(frac)),
            ])
            track.toolTip = s?["contextLabel"]?.stringValue ?? String(format: "%.0f%% context", frac * 100)
            stats.addArrangedSubview(track)
        } else if let tokens = s?["tokens"]?.numberValue, tokens > 0 {
            stats.addArrangedSubview(statLabel(Self.compactCount(tokens)))
        }
        if let cost = s?["cost"]?.numberValue, cost > 0 {
            stats.addArrangedSubview(statLabel(Self.formatAgentCost(cost), color: TspAskStyle.secondaryText))
        }
        let live = status == "running" || status == "pending"
        if live, let sentAge = s?["age"]?.numberValue {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: TspPalette.digitFont(size: 12, weight: .regular),
                .foregroundColor: TspAskStyle.secondaryText,
            ]
            let label = makeLabel(NSAttributedString(string: TspTextFormatter.formatDuration(node.displayedAgeMs(key: "stats.age", nowMs: nowMs) ?? sentAge), attributes: attrs), selectable: false, wraps: false)
            label.setContentCompressionResistancePriority(.init(740), for: .horizontal)
            label.setContentHuggingPriority(.required, for: .horizontal)
            stats.addArrangedSubview(label)
            registerAgentClock { [weak label, weak node] _, tickNowMs in
                guard let label, let node else { return }
                let ms = node.displayedAgeMs(key: "stats.age", nowMs: tickNowMs) ?? sentAge
                let next = TspTextFormatter.formatDuration(ms)
                if label.stringValue != next {
                    label.attributedStringValue = NSAttributedString(string: next, attributes: attrs)
                }
            }
        } else if !live, let took = s?["took"]?.numberValue ?? s?["age"]?.numberValue {
            stats.addArrangedSubview(statLabel(TspTextFormatter.formatDuration(took), color: TspPalette.dim))
        }
        return stats
    }

    /// Line 2: the retry countdown, else the running tool with its intent and live age.
    private func buildAgentNow(_ node: TspNode, status: String, sans: Bool, nowMs: Double) -> NSView? {
        let p = node.props
        if let retry = p["retry"], retry.objectValue != nil {
            let attempt = retry["attempt"]?.intValue ?? 1
            let max = retry["max"]?.intValue ?? 1
            let delay = retry["delay"]?.numberValue ?? 0
            let sentAge = retry["age"]?.numberValue ?? 0
            let retryAnchorMs = node.displayedAgeMs(key: "retry.age", nowMs: nowMs) == nil ? (nowMs - sentAge) : nil
            func left(_ now: Double) -> String {
                let elapsed = node.displayedAgeMs(key: "retry.age", nowMs: now) ?? retryAnchorMs.map { Swift.max(0, now - $0) } ?? sentAge
                return TspTextFormatter.formatDuration(Swift.max(0, delay - elapsed))
            }
            let row = agentStack(.horizontal, spacing: 0)
            row.addArrangedSubview(agentLabel("↻ retry \(attempt)/\(max) in ", sans: sans, size: 12, color: TspPalette.warning))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: TspPalette.digitFont(size: 12, weight: .regular),
                .foregroundColor: TspPalette.warning,
            ]
            let timer = makeLabel(NSAttributedString(string: left(nowMs), attributes: attrs), selectable: false, wraps: false)
            timer.setContentCompressionResistancePriority(.init(740), for: .horizontal)
            timer.setContentHuggingPriority(.required, for: .horizontal)
            row.addArrangedSubview(timer)
            row.toolTip = retry["error"]?.stringValue
            registerAgentClock { [weak timer] _, tickNowMs in
                guard let timer else { return }
                let next = left(tickNowMs)
                if timer.stringValue != next {
                    timer.attributedStringValue = NSAttributedString(string: next, attributes: attrs)
                }
            }
            return row
        }
        guard status == "running", let tool = p["tool"], tool.objectValue != nil else { return nil }
        let row = agentStack(.horizontal, spacing: 6)
        let toolName = tool["name"]?.stringValue ?? ""
        let symbol = TspPalette.symbolName(forIcon: toolName) ?? "wrench.adjustable"
        if let icon = agentSymbol(symbol, size: 10, color: TspPalette.muted) {
            row.addArrangedSubview(icon)
        }
        row.addArrangedSubview(agentLabel(toolName, sans: sans, size: 12, color: TspPalette.muted, compression: 760))
        if let intentText = tool["intent"]?.textValue, !intentText.isEmpty {
            let intent = makeLabel(agentText(tool["intent"], sans: sans, size: 12, color: TspAskStyle.secondaryText), selectable: false, wraps: false)
            intent.setContentCompressionResistancePriority(.init(150), for: .horizontal)
            row.addArrangedSubview(intent)
        }
        row.addArrangedSubview(agentFlexSpacer(minWidth: 8))
        if let sentAge = tool["age"]?.numberValue {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: TspPalette.digitFont(size: 12, weight: .regular),
                .foregroundColor: TspPalette.dim,
            ]
            let timer = makeLabel(NSAttributedString(string: TspTextFormatter.formatDuration(node.displayedAgeMs(key: "tool.age", nowMs: nowMs) ?? sentAge), attributes: attrs), selectable: false, wraps: false)
            timer.setContentCompressionResistancePriority(.init(740), for: .horizontal)
            row.addArrangedSubview(timer)
            registerAgentClock { [weak timer, weak node] _, tickNowMs in
                guard let timer, let node else { return }
                let ms = node.displayedAgeMs(key: "tool.age", nowMs: tickNowMs) ?? sentAge
                let next = TspTextFormatter.formatDuration(ms)
                if timer.stringValue != next {
                    timer.attributedStringValue = NSAttributedString(string: next, attributes: attrs)
                }
            }
        }
        return row
    }

    // MARK: - Checklist (`full`, `hud`, `reminder`)

    func buildChecklist(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool) -> NSView {
        let phases = Self.checklistPhases(node)
        switch node.props["mode"]?.stringValue {
        case "hud": return buildChecklistHud(node, phases: phases, doc: doc, surface: surface, sans: sans)
        case "reminder": return buildChecklistReminder(node, phases: phases, doc: doc, sans: sans)
        default: return buildChecklistFull(node, phases: phases, doc: doc, sans: sans)
        }
    }

    func isPhaseFolded(_ node: TspNode, _ phase: TspChecklistPhaseModel) -> Bool {
        agentUi.phaseFolds["\(node.id)|\(phase.id)"]
            ?? phase.collapsed
            ?? (phase.total > 0 && phase.done == phase.total)
    }

    func buildChecklistFull(_ node: TspNode, phases: [TspChecklistPhaseModel], doc: TspDocument, sans: Bool) -> NSStackView {
        let stack = agentStack(.vertical, spacing: 4)
        if phases.count == 1 && phases[0].titleText.isEmpty {
            appendChecklistItems(phases[0].items, to: stack, inset: 0, sans: sans)
            return stack
        }
        for phase in phases {
            let folded = isPhaseFolded(node, phase)
            let complete = phase.total > 0 && phase.done == phase.total
            let header = agentStack(.horizontal, spacing: 8)
            header.addArrangedSubview(TspProgressRingView(fraction: phase.total > 0 ? CGFloat(phase.done) / CGFloat(phase.total) : 0))
            let title = makeLabel(agentText(phase.title, sans: sans, size: 13, color: complete ? TspPalette.muted : TspPalette.fg, weight: .medium), selectable: false, wraps: false)
            title.setContentCompressionResistancePriority(.init(200), for: .horizontal)
            header.addArrangedSubview(title)
            let count = makeLabel(NSAttributedString(string: "\(phase.done)/\(phase.total)", attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12, weight: .regular),
                .foregroundColor: TspPalette.muted,
            ]), selectable: false, wraps: false)
            count.setContentCompressionResistancePriority(.required, for: .horizontal)
            header.addArrangedSubview(count)
            let box = TspInteractiveBox()
            box.translatesAutoresizingMaskIntoConstraints = false
            box.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
            box.onClick = { [weak self] _ in
                guard let self else { return }
                self.agentUi.phaseFolds["\(node.id)|\(phase.id)"] = !folded
                self.refreshLocalDisclosure(node, in: doc)
            }
            box.addSubview(header)
            NSLayoutConstraint.activate([
                box.heightAnchor.constraint(greaterThanOrEqualToConstant: 22),
                header.leadingAnchor.constraint(equalTo: box.leadingAnchor),
                header.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor),
                header.centerYAnchor.constraint(equalTo: box.centerYAnchor),
                header.topAnchor.constraint(greaterThanOrEqualTo: box.topAnchor),
            ])
            stack.addArrangedSubview(box)
            box.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            if !folded && !phase.items.isEmpty {
                let items = agentStack(.vertical, spacing: 2)
                appendChecklistItems(phase.items, to: items, inset: 0, sans: sans)
                let indented = askPadded(items, NSEdgeInsets(top: 0, left: 22, bottom: 0, right: 0))
                stack.addArrangedSubview(indented)
                indented.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
        }
        return stack
    }

    func appendChecklistItems(_ items: [TspChecklistItemModel], to stack: NSStackView, inset: CGFloat, sans: Bool) {
        for item in items {
            let row = agentStack(.horizontal, spacing: 8)
            row.alignment = .top
            let glyph: TspGlyphView
            let color: NSColor
            var weight: NSFont.Weight = .light
            switch item.status {
            case "done":
                glyph = TspGlyphView(.itemDone, color: TspPalette.success)
                color = TspPalette.muted
            case "active":
                glyph = TspGlyphView(.itemActive, color: TspPalette.accent)
                color = TspPalette.fg
                weight = .medium
            case "dropped":
                glyph = TspGlyphView(.itemDropped, color: TspPalette.dim)
                color = TspPalette.dim
            case "blocked":
                glyph = TspGlyphView(.itemBlocked, color: TspPalette.warning)
                color = TspAskStyle.secondaryText
            default:
                glyph = TspGlyphView(.itemPending, color: TspPalette.dim)
                color = TspAskStyle.secondaryText
            }
            let text = NSMutableAttributedString(attributedString: agentText(item.text, sans: sans, size: 13, color: color, weight: weight))
            let full = NSRange(location: 0, length: text.length)
            text.addAttribute(.foregroundColor, value: color, range: full)
            if item.status == "done" || item.status == "dropped" {
                text.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: full)
                text.addAttribute(.strikethroughColor, value: TspPalette.dim, range: full)
            }
            let label = makeLabel(text, selectable: true, wraps: true)
            label.setContentCompressionResistancePriority(.init(200), for: .horizontal)
            row.addArrangedSubview(askPadded(glyph, NSEdgeInsets(top: 2, left: 0, bottom: 0, right: 0)))
            row.addArrangedSubview(label)
            let itemStack = agentStack(.vertical, spacing: 1)
            itemStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: itemStack.widthAnchor).isActive = true
            if let noteText = item.note?.textValue, !noteText.isEmpty {
                let note = makeLabel(agentText(item.note, sans: sans, size: 12, color: item.status == "blocked" ? TspPalette.warning : TspPalette.muted), selectable: true, wraps: true)
                let padded = askPadded(note, NSEdgeInsets(top: 0, left: 22, bottom: 0, right: 0))
                itemStack.addArrangedSubview(padded)
                padded.widthAnchor.constraint(equalTo: itemStack.widthAnchor).isActive = true
            }
            let wrapped = inset > 0 ? askPadded(itemStack, NSEdgeInsets(top: 0, left: inset, bottom: 0, right: 0)) : itemStack
            stack.addArrangedSubview(wrapped)
            wrapped.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            wrapped.heightAnchor.constraint(greaterThanOrEqualToConstant: 20).isActive = true
        }
    }

    func buildChecklistReminder(_ node: TspNode, phases: [TspChecklistPhaseModel], doc: TspDocument, sans: Bool) -> NSView {
        let open = Self.checklistOpenItems(phases)
        let isOpen = agentUi.reminderOpen.contains(node.id)
        let stack = agentStack(.vertical, spacing: 2)
        let header = agentStack(.horizontal, spacing: 8)
        if let icon = agentSymbol("exclamationmark.triangle", size: 11, color: TspPalette.warning) {
            header.addArrangedSubview(icon)
        }
        header.addArrangedSubview(agentLabel("\(open.count) todo\(open.count == 1 ? "" : "s") still open", sans: sans, size: 13, color: TspAskStyle.secondaryText))
        if let note = node.props["note"], let noteText = note.textValue, !noteText.isEmpty {
            header.addArrangedSubview(makeLabel(agentText(note, sans: sans, size: 12, color: TspPalette.dim), selectable: false, wraps: false))
        }
        if let chevron = agentSymbol(isOpen ? "chevron.down" : "chevron.right", size: 9, color: TspPalette.muted, weight: .semibold) {
            (chevron as? TspAlignedIconView)?.verticalNudge = 0.75
            header.addArrangedSubview(chevron)
        }
        let box = TspInteractiveBox()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
        box.onClick = { [weak self] _ in
            guard let self else { return }
            if isOpen { self.agentUi.reminderOpen.remove(node.id) } else { self.agentUi.reminderOpen.insert(node.id) }
            self.refreshLocalDisclosure(node, in: doc)
        }
        box.addSubview(header)
        NSLayoutConstraint.activate([
            box.heightAnchor.constraint(greaterThanOrEqualToConstant: 20),
            header.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            header.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor),
            header.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            header.topAnchor.constraint(greaterThanOrEqualTo: box.topAnchor),
        ])
        stack.addArrangedSubview(box)
        box.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        if isOpen && !open.isEmpty {
            let items = agentStack(.vertical, spacing: 2)
            appendChecklistItems(open, to: items, inset: 0, sans: sans)
            let guided = agentGuided(items, lineX: 7, contentInset: 22, top: 2)
            stack.addArrangedSubview(guided)
            guided.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    /// The HUD todo: a one-line pill (`ring · current item · 2/4`); a click opens the full list.
    func buildChecklistHud(_ node: TspNode, phases: [TspChecklistPhaseModel], doc: TspDocument, surface: TspSurface, sans: Bool) -> NSView {
        let summary = Self.checklistHudSummary(phases)
        let inActivity = node.parentId.flatMap { doc.node($0) }?.role == "omp.hud.activity"
        let row = agentStack(.horizontal, spacing: 7)
        row.addArrangedSubview(TspProgressRingView(fraction: summary.total > 0 ? CGFloat(summary.done) / CGFloat(summary.total) : 0))
        let text = agentLabel(summary.text, sans: sans, size: 12.5, color: inActivity ? TspPalette.muted : TspPalette.fg, compression: 150)
        text.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        row.addArrangedSubview(text)
        let count = makeLabel(NSAttributedString(string: "\(summary.done)/\(summary.total)", attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 12.5),
            .foregroundColor: inActivity ? TspPalette.dim : TspPalette.muted,
        ]), selectable: false, wraps: false)
        count.setContentCompressionResistancePriority(.required, for: .horizontal)
        row.addArrangedSubview(count)

        let pill = TspInteractiveBox()
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.wantsLayer = true
        pill.layer?.cornerRadius = inActivity ? 6 : 13
        if !inActivity {
            pill.layer?.backgroundColor = TspAskStyle.raised.cgColor
            pill.layer?.borderWidth = 1
            pill.layer?.borderColor = TspAskStyle.hairline.cgColor
        }
        pill.addSubview(row)
        NSLayoutConstraint.activate([
            pill.heightAnchor.constraint(equalToConstant: inActivity ? 20 : 22),
            row.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: inActivity ? 6 : 8),
            row.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: inActivity ? -6 : -10),
            row.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
            pill.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
        ])
        pill.setContentHuggingPriority(.required, for: .horizontal)
        pill.toolTip = summary.text
        pill.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
        pill.onClick = { [weak self, weak pill] _ in
            guard let self, let pill else { return }
            if self.agentUi.hudPopover?.isShown == true && self.agentUi.hudPopoverNodeId == node.id {
                self.closeChecklistPopover()
            } else {
                self.session.sendActivate(surfaceId: surface.id, nodeId: node.id, item: .string("hud"))
                self.showChecklistPopover(node, doc: doc, surface: surface, sans: sans, anchor: pill)
            }
        }
        // A rebuild while the list is open updates content and positioning in place without
        // closing/reopening the popover (which is anchored to the persistent `dockContainer`).
        if agentUi.hudPopover?.isShown == true && agentUi.hudPopoverNodeId == node.id {
            agentUi.hudPopoverAnchor = pill
            DispatchQueue.main.async { [weak self, weak pill] in
                guard let self, let pill, pill.window != nil,
                      self.agentUi.hudPopover?.isShown == true,
                      self.agentUi.hudPopoverNodeId == node.id else { return }
                self.showChecklistPopover(node, doc: doc, surface: surface, sans: sans, anchor: pill)
            }
        }
        return pill
    }

    func checklistPopoverContent(_ node: TspNode, doc: TspDocument, sans: Bool) -> NSViewController {
        let list = buildChecklistFull(node, phases: Self.checklistPhases(node), doc: doc, sans: sans)
        let padded = askPadded(list, NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14))
        let paddedWidth = padded.widthAnchor.constraint(equalToConstant: 360)
        paddedWidth.isActive = true
        padded.layoutSubtreeIfNeeded()
        let height = min(420, max(40, padded.fittingSize.height))
        let controller = NSViewController()
        if padded.fittingSize.height > 420 {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: height))
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.scrollerStyle = .overlay
            scroll.layoutSubtreeIfNeeded()
            let contentW = scroll.contentView.bounds.width > 0 ? scroll.contentView.bounds.width : 360
            paddedWidth.constant = contentW
            padded.layoutSubtreeIfNeeded()
            let doc = FlippedView(frame: NSRect(x: 0, y: 0, width: contentW, height: padded.fittingSize.height))
            doc.addSubview(padded)
            NSLayoutConstraint.activate([
                padded.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
                padded.topAnchor.constraint(equalTo: doc.topAnchor),
            ])
            scroll.documentView = doc
            controller.view = scroll
        } else {
            let host = FlippedView(frame: NSRect(x: 0, y: 0, width: 360, height: height))
            host.addSubview(padded)
            NSLayoutConstraint.activate([
                padded.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                padded.topAnchor.constraint(equalTo: host.topAnchor),
            ])
            controller.view = host
        }
        controller.preferredContentSize = NSSize(width: 360, height: height)
        return controller
    }

    func closeChecklistPopover() {
        agentUi.removeHudPopoverMonitors()
        if agentUi.hudPopover?.isShown == true {
            agentUi.hudPopover?.close()
        } else {
            agentUi.hudPopoverNodeId = nil
            agentUi.hudPopoverAnchor = nil
        }
    }

    private func installHudPopoverMonitors() {
        agentUi.removeHudPopoverMonitors()
        agentUi.hudPopoverMouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            guard let self,
                  let popover = self.agentUi.hudPopover,
                  popover.isShown else { return event }
            if let popoverWindow = popover.contentViewController?.view.window,
               event.window === popoverWindow {
                return event
            }
            if let anchor = self.agentUi.hudPopoverAnchor,
               let anchorWindow = anchor.window,
               event.window === anchorWindow {
                let localPt = anchor.convert(event.locationInWindow, from: nil)
                if anchor.bounds.contains(localPt) {
                    // Let `pill.onClick` toggle the popover closed without a close-then-reopen flicker.
                    return event
                }
            }
            self.closeChecklistPopover()
            return event
        }
        agentUi.hudPopoverKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  let popover = self.agentUi.hudPopover,
                  popover.isShown,
                  event.keyCode == 0x35 else { return event } // Esc
            let popoverWindow = popover.contentViewController?.view.window
            guard event.window === self.window || event.window === popoverWindow else { return event }
            self.closeChecklistPopover()
            self.restoreAppropriateFirstResponder()
            return nil
        }
        agentUi.hudPopoverAppResignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.closeChecklistPopover()
            }
        }
    }

    func showChecklistPopover(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, anchor: NSView) {
        let popover = agentUi.hudPopover ?? {
            let created = NSPopover()
            created.behavior = .applicationDefined
            created.animates = false
            created.appearance = NSAppearance(named: .darkAqua)
            let delegate = TspPopoverCloseDelegate()
            created.delegate = delegate
            agentUi.hudPopoverDelegate = delegate
            agentUi.hudPopover = created
            return created
        }()
        agentUi.hudPopoverDelegate?.onClose = { [weak self] in
            guard let self else { return }
            self.agentUi.removeHudPopoverMonitors()
            self.agentUi.hudPopoverAnchor = nil
            guard let id = self.agentUi.hudPopoverNodeId else { return }
            self.agentUi.hudPopoverNodeId = nil
            self.session.sendActivate(surfaceId: surface.id, nodeId: id, item: .string("hud"))
        }
        agentUi.hudPopoverNodeId = node.id
        agentUi.hudPopoverAnchor = anchor
        let content = TspPalette.withSizeBump(0) { checklistPopoverContent(node, doc: doc, sans: sans) }
        popover.contentViewController = content
        popover.contentSize = content.preferredContentSize
        guard anchor.window != nil, dockContainer.window != nil else { return }
        let anchorRect = dockContainer.convert(anchor.bounds, from: anchor)
        if popover.isShown {
            if !anchorRect.isEmpty {
                popover.positioningRect = anchorRect
            }
        } else {
            popover.show(
                relativeTo: anchorRect,
                of: dockContainer,
                preferredEdge: dockContainer.isFlipped ? .minY : .maxY
            )
            installHudPopoverMonitors()
        }
    }

    /// The activity line: the working row flexes on the left, the todo pill hugs its content on the right.
    func buildHudActivity(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        let row = agentStack(.horizontal, spacing: 8)
        let children = node.children.compactMap { doc.node($0) }.filter { hasVisibleContent($0, in: doc) }
        let hasStatus = children.contains { $0.role == "omp.hud.status" }
        if !hasStatus {
            row.addArrangedSubview(agentFlexSpacer())
        }
        for child in children {
            let view = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            row.addArrangedSubview(view)
            if child.role == "omp.hud.status" {
                view.setContentHuggingPriority(.init(1), for: .horizontal)
                view.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            } else if child.kind == "checklist" || child.role == "omp.hud.todo" {
                view.setContentHuggingPriority(.required, for: .horizontal)
                view.setContentCompressionResistancePriority(.init(250), for: .horizontal)
                view.widthAnchor.constraint(lessThanOrEqualToConstant: 360).isActive = true
                if hasStatus {
                    view.widthAnchor.constraint(lessThanOrEqualTo: row.widthAnchor, multiplier: 0.5).isActive = true
                }
            } else {
                view.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            }
        }
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 22).isActive = true
        return row
    }

    // MARK: - Job lines (`omp.hud.jobs`)

    static let hudJobLineHeight: CGFloat = 22
    /// The working row's spinner center from the dock's content edge: a hooked line's trunk drops
    /// from it, an unhooked line's dot sits in its column.
    static let hudJobTrunkX: CGFloat = floor(("⠋" as NSString).size(withAttributes: [.font: TspPalette.monoFont(size: 13)]).width / 2) + 0.5

    /// The background jobs under the activity line: one compact line per job (`omp.hud.job`) and
    /// `+N more` (`omp.hud.job.more`). A click sends the line's `jobs.open=<id>`; its context menu
    /// lists the line's `actions.menu`.
    func buildHudJobs(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        let col = agentStack(.vertical, spacing: 0)
        let lines = node.children.compactMap { doc.node($0) }.filter { hasVisibleContent($0, in: doc) }
        let lastJobIndex = lines.lastIndex { $0.role == "omp.hud.job" || $0.role == "omp.hud.job.more" }
        for (idx, line) in lines.enumerated() {
            let view: NSView
            if line.role == "omp.hud.job" || line.role == "omp.hud.job.more" {
                view = attachActionsIfNeeded(
                    buildHudJobLine(line, last: idx == lastJobIndex, doc: doc, sans: sans, nowMs: nowMs),
                    node: line,
                    surface: surface
                )
                view.identifier = NSUserInterfaceItemIdentifier("tsp:\(line.id)")
            } else {
                view = buildView(for: line, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            }
            col.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
        }
        return col
    }

    /// One job line: `[hook] dot · name · tail … time`, a single 22pt line whose tail truncates first.
    func buildHudJobLine(_ node: TspNode, last: Bool, doc: TspDocument, sans: Bool, nowMs: Double) -> NSView {
        let row = agentStack(.horizontal, spacing: 8)
        let children = node.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        let hooked = children.contains { $0.role == "omp.hud.job.hook" }
        // Each label's resting and hovered colors, plus ranges that use the unstyled base ink.
        var tints: [(label: NSTextField, rest: NSColor, hover: NSColor, baseRanges: [NSRange]?)] = []
        func label(_ text: String, rest: NSColor, hover: NSColor, compression: Float) -> NSTextField {
            let field = agentLabel(text, sans: sans, size: 12, weight: .regular, color: rest, compression: compression)
            tints.append((field, rest, hover, nil))
            return field
        }
        func styledLabel(_ child: TspNode, rest: NSColor, hover: NSColor, compression: Float) -> NSTextField? {
            if let spans = child.props["spans"]?.arrayValue, !spans.isEmpty {
                let attr = TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseSize: 12, baseColor: rest)
                guard attr.length > 0 else { return nil }
                var baseRanges: [NSRange] = []
                attr.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: attr.length), options: []) { value, range, _ in
                    if value == nil || (value as? NSColor) == rest {
                        baseRanges.append(range)
                    }
                }
                let field = makeLabel(attr, selectable: false, wraps: false)
                field.setContentCompressionResistancePriority(.init(compression), for: .horizontal)
                field.setContentHuggingPriority(.required, for: .horizontal)
                tints.append((field, rest, hover, baseRanges))
                return field
            }
            let text = plainText(of: child)
            guard !text.isEmpty else { return nil }
            return label(text, rest: rest, hover: hover, compression: compression)
        }
        var grows = false
        for child in children {
            switch child.role {
            case "omp.hud.job.hook":
                row.addArrangedSubview(TspJobHookView(last: last))
            case "omp.hud.job.dot", "omp.hud.job.dot.queued":
                row.addArrangedSubview(TspJobDotView(queued: child.role == "omp.hud.job.dot.queued"))
            case "omp.hud.job.name":
                row.addArrangedSubview(label(plainText(of: child), rest: TspPalette.footerFg, hover: TspPalette.fg, compression: 300))
            case "omp.hud.job.tail":
                grows = true
                if let tail = styledLabel(child, rest: TspPalette.dim, hover: TspPalette.muted, compression: 100) {
                    tail.setContentHuggingPriority(.init(1), for: .horizontal)
                    row.addArrangedSubview(tail)
                } else {
                    row.addArrangedSubview(agentFlexSpacer())
                }
            default:
                if child.kind == "elapsed" {
                    if !grows {
                        grows = true
                        row.addArrangedSubview(agentFlexSpacer())
                    }
                    let timeView = buildHudJobTime(child, nowMs: nowMs)
                    if let timeLabel = timeView as? NSTextField {
                        tints.append((timeLabel, TspPalette.dim, TspPalette.muted, nil))
                    }
                    row.addArrangedSubview(timeView)
                } else if child.kind == "text",
                          let textLabel = styledLabel(child, rest: TspPalette.dim, hover: TspPalette.fg, compression: 300) {
                    row.addArrangedSubview(textLabel)
                }
            }
        }

        let box = TspJobLineView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.showsPointingHand = node.props["actions"]?["click"]?.stringValue.map { !$0.isEmpty && $0 != "status.context" } ?? false
        box.addSubview(row)
        NSLayoutConstraint.activate([
            box.heightAnchor.constraint(equalToConstant: Self.hudJobLineHeight),
            row.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: hooked ? Self.hudJobTrunkX - 0.5 : Self.hudJobTrunkX - 3),
            row.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: 0),
            row.centerYAnchor.constraint(equalTo: box.centerYAnchor),
        ])
        box.onHover = { hovered in
            for tint in tints {
                let color = hovered ? tint.hover : tint.rest
                let restyled = NSMutableAttributedString(attributedString: tint.label.attributedStringValue)
                if let baseRanges = tint.baseRanges {
                    for range in baseRanges where NSMaxRange(range) <= restyled.length {
                        restyled.addAttribute(.foregroundColor, value: color, range: range)
                    }
                } else {
                    restyled.addAttribute(.foregroundColor, value: color, range: NSRange(location: 0, length: restyled.length))
                }
                tint.label.attributedStringValue = restyled
            }
        }
        if let aria = node.props["aria"]?.stringValue, !aria.isEmpty {
            box.toolTip = aria
            box.setAccessibilityLabel(aria)
            box.setAccessibilityRole(.button)
        }
        return box
    }

    /// A job's clock (`omp.hud.job.time`): small tabular digits, dim, counting live.
    func buildHudJobTime(_ node: TspNode, nowMs: Double) -> NSView {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: TspPalette.digitFont(size: 11, weight: .regular),
            .foregroundColor: TspPalette.dim,
        ]
        let clock = node.props["format"]?.stringValue == "clock"
        let stopped = node.props["stopped"]?.numberValue
        func text(_ now: Double) -> String {
            let ms = stopped ?? node.displayedAgeMs(nowMs: now) ?? max(0, node.props["age"]?.numberValue ?? 0)
            return TspTextFormatter.formatDuration(ms, clock: clock)
        }
        let label = makeLabel(NSAttributedString(string: text(nowMs), attributes: attrs), selectable: false, wraps: false)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.setContentHuggingPriority(.required, for: .horizontal)
        guard stopped == nil else { return label }
        registerAgentClock { [weak label, weak node] _, tickNowMs in
            guard let label, node != nil else { return }
            let next = text(tickNowMs)
            if label.stringValue != next {
                let currentColor = label.attributedStringValue.length > 0
                    ? (label.attributedStringValue.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor ?? TspPalette.dim)
                    : TspPalette.dim
                var nextAttrs = attrs
                nextAttrs[.foregroundColor] = currentColor
                label.attributedStringValue = NSAttributedString(string: next, attributes: nextAttrs)
            }
        }
        return label
    }

    // MARK: - Thinking (`omp.thinking`, `omp.thinking.live`)

    func buildThinking(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        let headNode = sectionHeadNode(node, in: doc)
        let headId = headNode?.id ?? node.props["head"]?.stringValue
        let body = node.children.filter { $0 != headId }
            .compactMap { doc.node($0) }
            .filter { hasVisibleContent($0, in: doc) }
        let isLazyCollapsible = (node.props["collapsible"]?.boolValue == true)
            && (node.props["collapsed"]?.boolValue == true)
        let canToggle = ((node.props["collapsible"]?.boolValue ?? true) && !body.isEmpty) || isLazyCollapsible
        let collapsed = canToggle
            ? session.effectiveCollapsed(node: node, defaultValue: node.props["collapsed"]?.boolValue ?? false)
            : false

        let stack = agentStack(.vertical, spacing: 2)
        let head = agentStack(.horizontal, spacing: 6)
        head.setClippingResistancePriority(.required, for: .horizontal)
        func italicLabel(_ attr: NSAttributedString) -> NSTextField {
            let restyled = NSMutableAttributedString(attributedString: attr)
            restyled.addAttribute(.obliqueness, value: 0.12, range: NSRange(location: 0, length: restyled.length))
            let label = makeLabel(restyled, selectable: !canToggle, wraps: false)
            label.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            return label
        }
        func addHeadItem(_ item: TspNode) {
            if item.kind == "text" {
                head.addArrangedSubview(italicLabel(agentText(item.props["spans"] ?? item.props["text"], sans: sans, size: 12, color: TspPalette.muted)))
            } else {
                let view = buildView(for: item, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                view.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
                head.addArrangedSubview(view)
            }
        }
        if let spans = node.props["head"]?.arrayValue, !spans.isEmpty {
            head.addArrangedSubview(italicLabel(TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseSize: 12, baseColor: TspPalette.muted)))
        } else if let headNode {
            if headNode.kind == "row" {
                for cid in headNode.children {
                    guard let item = doc.node(cid), hasVisibleContent(item, in: doc) else { continue }
                    addHeadItem(item)
                }
            } else {
                addHeadItem(headNode)
            }
        }
        if canToggle, let chevron = agentSymbol(collapsed ? "chevron.right" : "chevron.down", size: 8, color: TspPalette.muted, weight: .semibold) {
            (chevron as? TspAlignedIconView)?.verticalNudge = collapsed ? 1.0 : 1.25
            chevron.alphaValue = 0.7
            if let last = head.arrangedSubviews.last { head.setCustomSpacing(4, after: last) }
            head.addArrangedSubview(chevron)
        }
        if !head.arrangedSubviews.isEmpty {
            let box = TspInteractiveBox()
            box.translatesAutoresizingMaskIntoConstraints = false
            box.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
            if canToggle {
                box.onClick = { [weak self] _ in
                    self?.session.toggleFold(surfaceId: surface.id, nodeId: node.id, key: node.siblingKey, currentlyCollapsed: collapsed)
                }
            }
            box.addSubview(head)
            NSLayoutConstraint.activate([
                box.heightAnchor.constraint(greaterThanOrEqualToConstant: 18),
                head.leadingAnchor.constraint(equalTo: box.leadingAnchor),
                head.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor),
                head.centerYAnchor.constraint(equalTo: box.centerYAnchor),
                head.topAnchor.constraint(greaterThanOrEqualTo: box.topAnchor),
            ])
            stack.addArrangedSubview(box)
            box.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        if !collapsed && !body.isEmpty {
            let current = isLastVisibleSibling(node, in: doc)
            let bodyStack = agentStack(.vertical, spacing: 4)
            var hasRail = false
            for child in body {
                let view: NSView
                if child.kind == "md" {
                    let built = buildThinkingMarkdown(child, current: current, doc: doc, sans: sans)
                    view = built.view
                    hasRail = hasRail || built.isRail
                } else {
                    view = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                    restyleThinking(view)
                }
                bodyStack.addArrangedSubview(view)
                pinVerticalChildWidth(view, node: child, to: bodyStack)
            }
            let guided: NSView = hasRail
                ? askPadded(bodyStack, NSEdgeInsets(top: 0, left: 3, bottom: 2, right: 0))
                : agentGuided(bodyStack, lineX: 3, contentInset: 14, top: 0, bottom: 2)
            stack.addArrangedSubview(guided)
            guided.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    func isLastVisibleSibling(_ node: TspNode, in doc: TspDocument) -> Bool {
        guard let parent = node.parentId.flatMap({ doc.node($0) }),
              let index = parent.children.firstIndex(of: node.id) else { return true }
        return !parent.children[(index + 1)...].contains { cid in
            doc.node(cid).map { hasVisibleContent($0, in: doc) } ?? false
        }
    }

    /// Thought prose recedes: italic, in the thinking ink; code keeps its own face.
    func restyleThinking(_ root: NSView) {
        func restyle(_ storage: NSMutableAttributedString) {
            let full = NSRange(location: 0, length: storage.length)
            storage.enumerateAttribute(.font, in: full) { value, range, _ in
                if let font = value as? NSFont, font.isFixedPitch { return }
                storage.addAttribute(.obliqueness, value: 0.12, range: range)
            }
            storage.enumerateAttribute(.foregroundColor, in: full) { value, range, _ in
                if let color = value as? NSColor, color == TspPalette.fg {
                    storage.addAttribute(.foregroundColor, value: TspPalette.muted, range: range)
                }
            }
        }
        if let field = root as? NSTextField, !field.isEditable {
            let storage = NSMutableAttributedString(attributedString: field.attributedStringValue)
            restyle(storage)
            field.attributedStringValue = storage
        } else if let textView = root as? NSTextView, !textView.isEditable, let storage = textView.textStorage {
            restyle(storage)
        }
        root.subviews.forEach(restyleThinking)
    }

    private func thinkingChunkView(_ text: String, id: String, sans: Bool) -> NSView {
        let chunk = TspNode(id: id, kind: "md", props: ["text": .string(text)], parentId: nil, version: 0, nowMs: 0)
        return buildMarkdown(chunk, sans: sans, thinking: true)
    }

    /// A thought's markdown as a step rail: one step reads as plain prose; several fold to their
    /// heads once the thought is no longer current, the newest staying open while it is.
    func buildThinkingMarkdown(_ md: TspNode, current: Bool, doc: TspDocument, sans: Bool) -> (view: NSView, isRail: Bool) {
        let streaming = md.props["stream"]?.boolValue == true
        let rail = Self.thinkingRail(md.props["text"]?.stringValue ?? "", streaming: streaming)
        if rail.steps.count <= 1 && rail.hidden.isEmpty {
            let view = buildMarkdown(md, sans: sans, thinking: true)
            return (view, false)
        }
        let multi = rail.steps.count > 1
        let column = agentStack(.vertical, spacing: 0)
        for (index, step) in rail.steps.enumerated() {
            let newest = index == rail.steps.count - 1
            let key = "\(md.id)#\(step.head)"
            let open = multi ? (agentUi.stepOpen[key] ?? (streaming || (current && newest))) : true
            let headChunk = rail.chunks[step.head]
            let shown = step.title ? headChunk : Self.thinkingShown(headChunk)

            let content = agentStack(.vertical, spacing: 4)
            let headRow = agentStack(.horizontal, spacing: 6)
            let headView: NSView
            if step.title {
                let plain = shown.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "**", with: "")
                headView = makeLabel(NSAttributedString(string: plain, attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 13, weight: .medium),
                    .foregroundColor: open ? TspAskStyle.secondaryText : TspPalette.muted,
                    .obliqueness: 0.12,
                ]), selectable: !multi, wraps: open)
            } else if open {
                headView = thinkingChunkView(shown, id: "\(md.id)#\(step.head)", sans: sans)
            } else {
                let firstLine = shown.split(separator: "\n").first.map(String.init) ?? shown
                let plain = firstLine.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
                headView = makeLabel(NSAttributedString(string: plain, attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 13),
                    .foregroundColor: TspPalette.muted,
                    .obliqueness: 0.12,
                ]), selectable: false, wraps: false)
            }
            headRow.alignment = (headView is NSTextField) ? .firstBaseline : .top
            headView.setContentCompressionResistancePriority(.init(200), for: .horizontal)
            headRow.addArrangedSubview(headView)
            if step.n > 1 {
                let liveRepeat = streaming && newest
                let count = makeLabel(NSAttributedString(string: "×\(step.n)", attributes: [
                    .font: TspPalette.digitFont(size: 10, weight: .medium),
                    .foregroundColor: liveRepeat ? TspPalette.accent : TspPalette.dim,
                ]), selectable: false, wraps: false)
                count.setContentCompressionResistancePriority(.required, for: .horizontal)
                count.toolTip = "Said \(step.n) times"
                headRow.addArrangedSubview(count)
            }
            if multi {
                let box = TspInteractiveBox()
                box.translatesAutoresizingMaskIntoConstraints = false
                box.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
                box.onClick = { [weak self] _ in
                    guard let self else { return }
                    self.agentUi.stepOpen[key] = !open
                    self.refreshLocalDisclosure(md, in: doc)
                }
                box.addSubview(headRow)
                NSLayoutConstraint.activate([
                    headRow.leadingAnchor.constraint(equalTo: box.leadingAnchor),
                    headRow.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor),
                    headRow.topAnchor.constraint(equalTo: box.topAnchor),
                    headRow.bottomAnchor.constraint(equalTo: box.bottomAnchor),
                ])
                if open { headRow.widthAnchor.constraint(equalTo: box.widthAnchor).isActive = true }
                content.addArrangedSubview(box)
                box.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
            } else {
                content.addArrangedSubview(headRow)
                headRow.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
            }
            if open {
                for restIndex in step.rest {
                    let view = thinkingChunkView(rail.chunks[restIndex], id: "\(md.id)#\(restIndex)", sans: sans)
                    content.addArrangedSubview(view)
                    view.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
                }
            }

            let stepView: NSView
            if multi {
                let row = agentStack(.horizontal, spacing: 0)
                row.alignment = .top
                let gutter = TspStepGutterView(first: index == 0, last: newest, open: open)
                let padded = askPadded(content, NSEdgeInsets(top: 0, left: 0, bottom: newest ? 0 : 4, right: 0))
                row.addArrangedSubview(gutter)
                row.addArrangedSubview(padded)
                gutter.heightAnchor.constraint(equalTo: row.heightAnchor).isActive = true
                stepView = row
            } else {
                stepView = content
            }
            column.addArrangedSubview(stepView)
            stepView.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        }
        return (column, multi)
    }

    // MARK: - Errors (`omp.error`, `omp.error.actions`, `omp.assistant.rewound`)

    func buildErrorCard(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        let frame = FlippedView()
        frame.translatesAutoresizingMaskIntoConstraints = false
        frame.wantsLayer = true
        frame.layer?.backgroundColor = TspPalette.error.withAlphaComponent(0.06).cgColor
        frame.layer?.borderColor = TspPalette.error.withAlphaComponent(0.14).cgColor
        frame.layer?.borderWidth = 1
        frame.layer?.cornerRadius = 8
        frame.layer?.masksToBounds = true

        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.wantsLayer = true
        bar.layer?.backgroundColor = TspPalette.error.cgColor
        frame.addSubview(bar)

        let stack = agentStack(.vertical, spacing: 6)
        stack.edgeInsets = NSEdgeInsets(top: 7, left: 11, bottom: 7, right: 10)
        let headNode = sectionHeadNode(node, in: doc)
        let head = agentStack(.horizontal, spacing: 8)
        if let icon = agentSymbol("xmark.circle", size: 14, color: TspPalette.error) {
            head.addArrangedSubview(icon)
        }
        if let spans = node.props["head"]?.arrayValue, !spans.isEmpty {
            head.addArrangedSubview(makeLabel(TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseSize: 13, baseColor: TspPalette.error), selectable: true, wraps: true))
        } else if let headNode {
            let view = buildView(for: headNode, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            view.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            head.addArrangedSubview(view)
        } else if let title = node.props["title"]?.stringValue {
            head.addArrangedSubview(agentLabel(title, sans: sans, size: 13, weight: .medium, color: TspPalette.error))
        }
        stack.addArrangedSubview(head)
        head.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -21).isActive = true

        let bodyNodes = node.children.filter { $0 != headNode?.id }
            .compactMap { doc.node($0) }
            .filter { hasVisibleContent($0, in: doc) }
        for child in bodyNodes {
            let view = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            let indented = askPadded(view, NSEdgeInsets(top: 0, left: 24, bottom: 0, right: 0))
            stack.addArrangedSubview(indented)
            indented.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -21).isActive = true
        }

        frame.addSubview(stack)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: frame.leadingAnchor),
            bar.topAnchor.constraint(equalTo: frame.topAnchor),
            bar.bottomAnchor.constraint(equalTo: frame.bottomAnchor),
            bar.widthAnchor.constraint(equalToConstant: 2),
            stack.leadingAnchor.constraint(equalTo: frame.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: frame.trailingAnchor),
            stack.topAnchor.constraint(equalTo: frame.topAnchor),
            stack.bottomAnchor.constraint(equalTo: frame.bottomAnchor),
        ])
        return frame
    }

    func buildErrorMessage(_ node: TspNode, sans: Bool) -> NSView {
        let attr = agentText(node.props["spans"] ?? node.props["text"], sans: sans, size: 12, color: TspAskStyle.secondaryText)
        let label = makeLabel(attr, selectable: true, wraps: true)
        if let lines = node.props["lines"]?.intValue, lines > 0 {
            label.maximumNumberOfLines = lines
            label.cell?.truncatesLastVisibleLine = true
        }
        return label
    }

    func buildErrorActions(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        let row = agentStack(.horizontal, spacing: 4)
        for child in node.children.compactMap({ doc.node($0) }) where hasVisibleContent(child, in: doc) {
            let view = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            view.setContentHuggingPriority(.required, for: .horizontal)
            row.addArrangedSubview(view)
        }
        // Plates carry their own 8pt inset; pull the row so the first label lines up with the text above.
        let box = FlippedView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: -8),
            row.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor),
            row.topAnchor.constraint(equalTo: box.topAnchor),
            row.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        return box
    }

    func buildErrorAction(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        let parent = node.parentId.flatMap { doc.node($0) }
        let firstVisibleId = parent?.children.first(where: { cid in
            doc.node(cid).map { self.hasVisibleContent($0, in: doc) } ?? false
        })
        let isPrimary = firstVisibleId == node.id
        let row = agentStack(.horizontal, spacing: 6)
        for child in node.children.compactMap({ doc.node($0) }) where hasVisibleContent(child, in: doc) {
            if child.kind == "text" {
                let lbl = makeLabel(agentText(child.props["spans"] ?? child.props["text"], sans: sans, size: 12, color: isPrimary ? TspPalette.fg : TspAskStyle.secondaryText, weight: .medium), selectable: false, wraps: false)
                row.addArrangedSubview(TspLabelAlignment.inkCenteredWrapper(for: lbl))
            } else {
                row.addArrangedSubview(buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs))
            }
        }
        let plate = FlippedView()
        plate.translatesAutoresizingMaskIntoConstraints = false
        plate.wantsLayer = true
        plate.layer?.cornerRadius = 6
        if isPrimary {
            plate.layer?.backgroundColor = TspAskStyle.fill.cgColor
            plate.layer?.borderWidth = 1
            plate.layer?.borderColor = TspAskStyle.hairline.cgColor
        }
        plate.addSubview(row)
        NSLayoutConstraint.activate([
            plate.heightAnchor.constraint(equalToConstant: 24),
            row.leadingAnchor.constraint(equalTo: plate.leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: plate.trailingAnchor, constant: -8),
            row.centerYAnchor.constraint(equalTo: plate.centerYAnchor),
        ])
        plate.setContentHuggingPriority(.required, for: .horizontal)
        return plate
    }

    /// An answer TTSR rewound: its prose recedes; the `↺ rewound` tag stays legible.
    func buildRewound(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        let stack = agentStack(node.kind == "row" ? .horizontal : .vertical, spacing: 4)
        // In place of an `omp.assistant` turn it keeps that turn's inset.
        if !isInsideAssistantTurn(node, in: doc) {
            stack.edgeInsets = NSEdgeInsets(top: 1, left: 8, bottom: 0, right: 8)
        }
        for child in node.children.compactMap({ doc.node($0) }) where hasVisibleContent(child, in: doc) {
            let view = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            if child.kind != "badge" {
                view.alphaValue = 0.45
            }
            stack.addArrangedSubview(view)
            if stack.orientation == .vertical {
                pinVerticalChildWidth(view, node: child, to: stack, inset: stack.edgeInsets.left + stack.edgeInsets.right)
            }
        }
        return stack
    }

    // MARK: - Toasts (floating, bottom-centered above the dock)

    /// A toast in the tree takes no space; omp's notices float (`reconcileToasts`).
    func buildToast(_ node: TspNode, sans: Bool) -> NSView {
        let empty = NSView()
        empty.translatesAutoresizingMaskIntoConstraints = false
        empty.heightAnchor.constraint(equalToConstant: 0).isActive = true
        return empty
    }

    /// Toasts that float instead of drawing inline: every toast but a compaction stub in the
    /// transcript (drawn as its compaction line) and suppressed copy receipts.
    func isFloatingToast(_ node: TspNode, in doc: TspDocument) -> Bool {
        guard node.kind == "toast", !shouldSuppressToast(node) else { return false }
        return node.parentId == "layer" || !isCompactionNode(node, in: doc)
    }

    enum ToastLevel { case success, info, warning, error }

    static func toastLevel(_ tone: String?) -> ToastLevel {
        switch tone {
        case "info", "accent", "neutral", "pending", "muted": return .info
        case "warn", "warning": return .warning
        case "error": return .error
        default: return .success
        }
    }

    /// How long a toast stays (ms): 2.2s receipts, 5.2s notices, 6s with an action; `ttl` only shortens.
    static func toastStayMs(_ node: TspNode) -> Double {
        let hasAction = !(node.props["action"]?.stringValue ?? "").isEmpty
        let base: Double = hasAction ? 6000 : (toastLevel(node.props["tone"]?.stringValue) == .success ? 2200 : 5200)
        if let ttl = node.props["ttl"]?.numberValue, ttl >= 0 { return min(ttl, base) }
        return base
    }

    private static func toastSignature(_ node: TspNode) -> String {
        let p = node.props
        return [
            p["text"]?.textValue ?? "", p["sub"]?.textValue ?? "", p["tone"]?.stringValue ?? "",
            p["ttl"]?.numberValue.map { String($0) } ?? "", p["action"]?.stringValue ?? "", p["label"]?.stringValue ?? "",
        ].joined(separator: "\u{1F}")
    }

    /// Shows new or changed toasts in the single floating slot and drops deleted ones; toasts
    /// already present when a surface (re)opens are recorded without popping up.
    func reconcileToasts(surface: TspSurface, doc: TspDocument, sans: Bool, mainDirty: Bool = true) {
        if let popoverId = agentUi.hudPopoverNodeId, doc.node(popoverId) == nil {
            closeChecklistPopover()
        }
        let surfaceKey = "\(surface.id)#\(surface.incarnation)"
        let quiet = agentUi.toastSurfaceKey != surfaceKey
        if quiet {
            agentUi.toastSurfaceKey = surfaceKey
            agentUi.toastSeen.removeAll()
            cachedMainToastIds.removeAll()
            dismissFloatingToast()
        }
        var present = Set<String>()
        var fresh: [TspNode] = []
        func inspectToast(_ node: TspNode) {
            present.insert(node.id)
            let signature = Self.toastSignature(node)
            if agentUi.toastSeen[node.id] != signature {
                agentUi.toastSeen[node.id] = signature
                if !quiet { fresh.append(node) }
            }
        }
        if mainDirty || quiet {
            var mainToastIds: [String] = []
            for cid in doc.mainNode?.children ?? [] {
                guard let node = doc.node(cid), node.kind == "toast" else { continue }
                mainToastIds.append(node.id)
                guard !node.isHidden, isFloatingToast(node, in: doc) else { continue }
                inspectToast(node)
            }
            cachedMainToastIds = mainToastIds
        } else {
            for id in cachedMainToastIds {
                guard let node = doc.node(id), node.kind == "toast", !node.isHidden, isFloatingToast(node, in: doc) else { continue }
                inspectToast(node)
            }
        }
        for region in [doc.dockNode, doc.layerNode] {
            for cid in region?.children ?? [] {
                guard let node = doc.node(cid), node.kind == "toast", !node.isHidden, isFloatingToast(node, in: doc) else { continue }
                inspectToast(node)
            }
        }
        if agentUi.toastSeen.count > present.count {
            agentUi.toastSeen = agentUi.toastSeen.filter { present.contains($0.key) }
        }
        if let active = agentUi.activeToastId, !present.contains(active) {
            dismissFloatingToast()
        }
        for node in fresh {
            let hasAction = !(node.props["action"]?.stringValue ?? "").isEmpty
            let level = Self.toastLevel(node.props["tone"]?.stringValue)
            let protected = hasAction || level == .warning || level == .error
            if let active = agentUi.activeToastId, active != node.id, agentUi.activeToastProtected, !protected {
                continue
            }
            showFloatingToast(node, surface: surface, sans: sans, protected: protected)
        }
        agentUi.toastBottom?.constant = dockSeparator.isHidden ? -28 : -12
    }

    func dismissFloatingToast() {
        agentUi.toastDismiss?.cancel()
        agentUi.toastDismiss = nil
        agentUi.toastView?.removeFromSuperview()
        agentUi.toastView = nil
        agentUi.toastBottom = nil
        agentUi.activeToastId = nil
        agentUi.activeToastProtected = false
    }

    func showFloatingToast(_ node: TspNode, surface: TspSurface, sans: Bool, protected: Bool) {
        let stay = Self.toastStayMs(node)
        guard stay > 0 else { return }
        dismissFloatingToast()
        let view = TspPalette.withSizeBump(0) { buildFloatingToastView(node, surface: surface, sans: sans) }
        addSubview(view)
        let bottom = view.bottomAnchor.constraint(equalTo: dockSeparator.topAnchor, constant: dockSeparator.isHidden ? -28 : -12)
        let maxToPane = view.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32)
        maxToPane.priority = .init(999)
        NSLayoutConstraint.activate([
            view.centerXAnchor.constraint(equalTo: centerXAnchor),
            bottom,
            maxToPane,
            view.widthAnchor.constraint(lessThanOrEqualToConstant: 560),
        ])
        agentUi.toastView = view
        agentUi.toastBottom = bottom
        agentUi.activeToastId = node.id
        agentUi.activeToastProtected = protected
        let work = DispatchWorkItem { [weak self, weak view] in
            guard let self, let view, self.agentUi.toastView === view else { return }
            self.dismissFloatingToast()
        }
        agentUi.toastDismiss = work
        DispatchQueue.main.asyncAfter(deadline: .now() + stay / 1000, execute: work)
    }

    func buildFloatingToastView(_ node: TspNode, surface: TspSurface, sans: Bool) -> NSView {
        let p = node.props
        let level = Self.toastLevel(p["tone"]?.stringValue)
        let sub: String = {
            let first = (p["sub"]?.textValue ?? "").split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
            let trimmed = first.trimmingCharacters(in: .whitespaces)
            return trimmed.count > 120 ? String(trimmed.prefix(119)) + "…" : trimmed
        }()
        let action = p["action"]?.stringValue ?? ""
        let full = !action.isEmpty || !sub.isEmpty || level == .warning || level == .error

        let toast = TspToastView()
        toast.translatesAutoresizingMaskIntoConstraints = false
        toast.wantsLayer = true
        toast.layer?.backgroundColor = TspAskStyle.raised.cgColor
        toast.layer?.borderColor = TspPalette.border.cgColor
        toast.layer?.borderWidth = 1
        toast.layer?.cornerRadius = full ? 12 : 10
        toast.shadow = {
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.45)
            shadow.shadowBlurRadius = 14
            shadow.shadowOffset = NSSize(width: 0, height: -4)
            return shadow
        }()

        let row = agentStack(.horizontal, spacing: full ? 10 : 8)
        let (symbol, tint): (String, NSColor) = switch level {
        case .success: ("checkmark", TspPalette.success)
        case .info: ("info.circle", TspPalette.accent)
        case .warning: ("exclamationmark.triangle", TspPalette.warning)
        case .error: ("exclamationmark.triangle", TspPalette.error)
        }
        if let icon = agentSymbol(symbol, size: full ? 13 : 12, color: tint, weight: .semibold) {
            row.addArrangedSubview(icon)
        }
        let text = makeLabel(agentText(p["text"], sans: sans, size: 13.5, color: TspPalette.fg), selectable: false, wraps: false)
        text.setContentCompressionResistancePriority(.init(200), for: .horizontal)
        text.setContentHuggingPriority(.required, for: .horizontal)
        if sub.isEmpty {
            row.addArrangedSubview(text)
        } else {
            let column = agentStack(.vertical, spacing: 1)
            column.addArrangedSubview(text)
            column.addArrangedSubview(agentLabel(sub, sans: sans, size: 12.5, color: TspPalette.muted, compression: 150))
            row.addArrangedSubview(column)
        }
        if !action.isEmpty {
            let name = action.split(separator: "=", maxSplits: 1).first.map(String.init) ?? action
            let label = p["label"]?.stringValue ?? name.prefix(1).uppercased() + name.dropFirst()
            let buttonLabel = agentLabel(label, sans: sans, size: 12.5, weight: .medium, color: TspPalette.fg)
            let button = TspLabelAlignment.makePill(
                label: buttonLabel,
                background: TspAskStyle.fillStrong,
                cornerRadius: 6,
                horizontalPadding: 10,
                verticalPadding: 0,
                fixedHeight: 26,
                interactive: true,
                accessibilityLabel: label
            )
            if let interactive = button as? TspInteractiveBox {
                interactive.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
                interactive.onClick = { [weak self] _ in
                    guard let self else { return }
                    self.dismissFloatingToast()
                    self.session.sendAction(surfaceId: surface.id, nodeId: node.id, rawAction: action)
                }
            }
            row.addArrangedSubview(button)
        }
        toast.addSubview(row)
        let insets = full
            ? NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 16)
            : NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 12)
        NSLayoutConstraint.activate([
            toast.heightAnchor.constraint(greaterThanOrEqualToConstant: full ? 40 : 32),
            row.leadingAnchor.constraint(equalTo: toast.leadingAnchor, constant: insets.left),
            row.trailingAnchor.constraint(equalTo: toast.trailingAnchor, constant: -insets.right),
            row.topAnchor.constraint(greaterThanOrEqualTo: toast.topAnchor, constant: insets.top),
            row.centerYAnchor.constraint(equalTo: toast.centerYAnchor),
        ])
        toast.identifier = NSUserInterfaceItemIdentifier("tsp-toast:\(node.id)")
        return toast
    }
}
