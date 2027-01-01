import AppKit

// MARK: - `json`: a raw JSON value as a foldable tree

extension TspSurfaceView {
    /// `json` (`value`, `open`): the value's top-level entries, containers folded past `open`
    /// levels. Folding is local; the reader's choices survive rebuilds of the node.
    func buildJson(_ node: TspNode) -> NSView {
        let state = markdownWidgetState
        let key = node.id
        let view = TspJsonView(
            value: node.props["value"] ?? .null,
            open: max(0, node.props["open"]?.intValue ?? 0),
            overrides: state.jsonFolds[key] ?? [:]
        ) { [weak self] attributed, selectable in
            self?.makeLabel(attributed, selectable: selectable, wraps: true)
                ?? NSTextField(labelWithAttributedString: attributed)
        }
        view.onToggle = { [weak state] overrides in state?.jsonFolds[key] = overrides }
        view.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
        return view
    }
}

final class TspJsonView: NSView {
    /// A container whose one-line form fits this many characters shows whole on its row.
    static let inlineLimit = 60
    /// Items of an open array drawn before a "… N more" row.
    static let maxArrayRows = 100

    enum Style: Equatable {
        case key, index, string, number, literal, punct
    }

    struct Row: Equatable {
        var depth: Int
        /// The fold this row toggles (containers too long for one row, multi-line strings).
        var toggle: String?
        var isOpen: Bool
        var spans: [(String, Style)]

        var text: String { spans.map(\.0).joined() }

        static func == (a: Row, b: Row) -> Bool {
            a.depth == b.depth && a.toggle == b.toggle && a.isOpen == b.isOpen
                && a.spans.map(\.0) == b.spans.map(\.0) && a.spans.map(\.1) == b.spans.map(\.1)
        }
    }

    override var isFlipped: Bool { true }

    private let value: TspValue
    private let open: Int
    private(set) var overrides: [String: Bool]
    private let makeLabel: @MainActor (NSAttributedString, Bool) -> NSTextField
    private let stack = NSStackView()
    var onToggle: (([String: Bool]) -> Void)?
    var onFocusTerminal: (() -> Void)?

    init(
        value: TspValue,
        open: Int,
        overrides: [String: Bool],
        makeLabel: @escaping @MainActor (NSAttributedString, Bool) -> NSTextField
    ) {
        self.value = value
        self.open = open
        self.overrides = overrides
        self.makeLabel = makeLabel
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentCompressionResistancePriority(.init(1), for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 1
        stack.setClippingResistancePriority(.init(1), for: .horizontal)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        rebuild()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// The rows drawn now.
    var rows: [Row] { Self.rows(value, open: open, overrides: overrides) }

    func toggle(_ path: String) {
        guard let row = rows.first(where: { $0.toggle == path }) else { return }
        overrides[path] = !row.isOpen
        rebuild()
        onToggle?(overrides)
    }

    private func rebuild() {
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        let font = TspPalette.monoFont(size: 12)
        for row in rows {
            let text = NSMutableAttributedString()
            for (piece, style) in row.spans {
                let run = NSMutableAttributedString(string: piece, attributes: [
                    .font: font, .foregroundColor: Self.color(style),
                ])
                if style == .string {
                    TspTextFormatter.applyDetectedURLs(to: run)
                }
                text.append(run)
            }
            let label = makeLabel(text, row.toggle == nil)
            let indent = CGFloat(row.depth) * 14
            let container: NSView
            if let path = row.toggle {
                let box = TspInteractiveBox()
                box.onClick = { [weak self] _ in self?.toggle(path) }
                box.onFocusTerminal = onFocusTerminal
                let chevron = NSImageView()
                chevron.translatesAutoresizingMaskIntoConstraints = false
                chevron.contentTintColor = TspPalette.muted
                chevron.image = NSImage(
                    systemSymbolName: row.isOpen ? "chevron.down" : "chevron.right",
                    accessibilityDescription: row.isOpen ? "Collapse" : "Expand"
                )?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 8, weight: .semibold))
                box.addSubview(chevron)
                NSLayoutConstraint.activate([
                    chevron.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: indent),
                    chevron.widthAnchor.constraint(equalToConstant: 10),
                    chevron.centerYAnchor.constraint(equalTo: label.firstBaselineAnchor, constant: -4),
                ])
                container = box
            } else {
                container = FlippedView()
            }
            container.translatesAutoresizingMaskIntoConstraints = false
            container.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            container.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: indent + 14),
                label.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor),
                label.topAnchor.constraint(equalTo: container.topAnchor),
                label.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
            stack.addArrangedSubview(container)
            container.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }

    private static func color(_ style: Style) -> NSColor {
        switch style {
        case .key: return TspPalette.muted
        case .index, .punct: return TspPalette.dim
        case .string: return TspPalette.success
        case .number: return TspPalette.warning
        case .literal: return TspPalette.info
        }
    }

    // MARK: Model

    static func rows(_ value: TspValue, open: Int, overrides: [String: Bool]) -> [Row] {
        var out: [Row] = []
        switch value {
        case .object(let o) where !o.isEmpty:
            appendEntries(of: value, depth: 0, path: "", open: open, overrides: overrides, into: &out)
        case .array(let a) where !a.isEmpty:
            appendEntries(of: value, depth: 0, path: "", open: open, overrides: overrides, into: &out)
        default:
            appendEntry(label: [], value: value, depth: 0, path: "$", open: open, overrides: overrides, into: &out)
        }
        return out
    }

    private static func appendEntries(
        of value: TspValue, depth: Int, path: String, open: Int, overrides: [String: Bool], into out: inout [Row]
    ) {
        switch value {
        case .object(let o):
            for key in o.keys.sorted() {
                appendEntry(
                    label: [(keyText(key), .key), (": ", .punct)], value: o[key] ?? .null,
                    depth: depth, path: path + "/" + key, open: open, overrides: overrides, into: &out
                )
            }
        case .array(let a):
            let shown = min(a.count, maxArrayRows)
            let width = String(max(0, shown - 1)).count
            for (i, item) in a.prefix(shown).enumerated() {
                let index = String(i)
                appendEntry(
                    label: [(String(repeating: " ", count: width - index.count) + index + "  ", .index)], value: item,
                    depth: depth, path: path + "/" + index, open: open, overrides: overrides, into: &out
                )
            }
            if a.count > shown {
                out.append(Row(depth: depth, toggle: nil, isOpen: false, spans: [("… \(a.count - shown) more", .punct)]))
            }
        default:
            break
        }
    }

    private static func appendEntry(
        label: [(String, Style)], value: TspValue, depth: Int, path: String,
        open: Int, overrides: [String: Bool], into out: inout [Row]
    ) {
        let isOpen = overrides[path] ?? (depth < open)
        let isContainer: Bool
        switch value {
        case .object(let o): isContainer = !o.isEmpty
        case .array(let a): isContainer = !a.isEmpty
        default: isContainer = false
        }
        if isContainer {
            if let whole = inlineText(value, limit: inlineLimit) {
                out.append(Row(depth: depth, toggle: nil, isOpen: false, spans: label + [(whole, .punct)]))
                return
            }
            out.append(Row(depth: depth, toggle: path, isOpen: isOpen, spans: label + [(preview(value), .punct)]))
            if isOpen {
                appendEntries(of: value, depth: depth + 1, path: path, open: open, overrides: overrides, into: &out)
            }
            return
        }
        switch value {
        case .string(let s) where s.contains("\n"):
            let lines = s.split(separator: "\n", omittingEmptySubsequences: false)
            let head = quoted(String(lines[0])) + " … (\(lines.count) lines)"
            out.append(Row(depth: depth, toggle: path, isOpen: isOpen, spans: label + [(head, .string)]))
            if isOpen {
                for line in lines {
                    out.append(Row(depth: depth + 1, toggle: nil, isOpen: false, spans: [(String(line), .string)]))
                }
            }
        default:
            out.append(Row(depth: depth, toggle: nil, isOpen: false, spans: label + [scalar(value)]))
        }
    }

    // MARK: Text forms

    private static func scalar(_ value: TspValue) -> (String, Style) {
        switch value {
        case .string(let s): return (quoted(s), .string)
        case .number(let n): return (number(n), .number)
        case .bool(let b): return (b ? "true" : "false", .literal)
        case .null: return ("null", .literal)
        case .object: return ("{}", .punct)
        case .array: return ("[]", .punct)
        }
    }

    static func number(_ n: Double) -> String {
        if n.isFinite, n.rounded() == n, abs(n) < 1e15 { return String(Int64(n)) }
        return String(n)
    }

    static func quoted(_ s: String) -> String {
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

    /// A key bare when it reads as an identifier, else quoted.
    static func keyText(_ key: String) -> String {
        let bare = !key.isEmpty && key.first.map { $0.isLetter || $0 == "_" || $0 == "$" } == true
            && key.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" }
        return bare ? key : quoted(key)
    }

    /// The value's whole one-line form, or `nil` once it passes `limit` characters (no limit: whole).
    static func inlineText(_ value: TspValue, limit: Int? = nil) -> String? {
        var out = ""
        return appendInline(value, to: &out, limit: limit) ? out : nil
    }

    private static func appendInline(_ value: TspValue, to out: inout String, limit: Int?) -> Bool {
        func fits() -> Bool { limit.map { out.count <= $0 } ?? true }
        switch value {
        case .object(let o):
            out += "{"
            for (i, key) in o.keys.sorted().enumerated() {
                if i > 0 { out += ", " }
                out += keyText(key) + ": "
                guard fits(), appendInline(o[key] ?? .null, to: &out, limit: limit) else { return false }
            }
            out += "}"
        case .array(let a):
            out += "["
            for (i, item) in a.enumerated() {
                if i > 0 { out += ", " }
                guard fits(), appendInline(item, to: &out, limit: limit) else { return false }
            }
            out += "]"
        default:
            out += scalar(value).0
        }
        return fits()
    }

    /// A folded container's one-line preview: nested containers as `{…}` / `[…]`, cut to fit.
    static func preview(_ value: TspValue) -> String {
        func short(_ v: TspValue) -> String {
            switch v {
            case .object(let o): return o.isEmpty ? "{}" : "{…}"
            case .array(let a): return a.isEmpty ? "[]" : "[…]"
            case .string(let s) where s.count > 24: return String(quoted(String(s.prefix(24))).dropLast()) + "…\""
            default: return scalar(v).0
            }
        }
        var parts: [String] = []
        let open: String, close: String
        switch value {
        case .object(let o):
            (open, close) = ("{", "}")
            parts = o.keys.sorted().map { keyText($0) + ": " + short(o[$0] ?? .null) }
        case .array(let a):
            (open, close) = ("(\(a.count)) [", "]")
            parts = a.map(short)
        default:
            return scalar(value).0
        }
        var body = ""
        for (i, part) in parts.enumerated() {
            let next = (i > 0 ? ", " : "") + part
            if open.count + body.count + next.count + close.count > inlineLimit, i > 0 {
                body += ", …"
                break
            }
            body += next
        }
        return open + body + close
    }
}
