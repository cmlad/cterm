import Foundation

/// Sendable JSON value tree used across TSP wire parsing, document storage, and event encoding.
nonisolated enum TspValue: Equatable, Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([TspValue])
    case object([String: TspValue])

    var stringValue: String? {
        if case let .string(s) = self { return s }
        return nil
    }

    /// Display text of a prop that omp sends either as a string or as a styled span array (`[{t,s}]`).
    var textValue: String? {
        if case let .string(s) = self { return s }
        guard case let .array(spans) = self else { return nil }
        let joined = spans.compactMap { $0["t"]?.stringValue }.joined()
        return joined.isEmpty ? nil : joined
    }

    var boolValue: Bool? {
        if case let .bool(b) = self { return b }
        return nil
    }

    var numberValue: Double? {
        if case let .number(n) = self { return n }
        return nil
    }

    var intValue: Int? {
        guard case let .number(n) = self, n.isFinite, n.rounded() == n else { return nil }
        return Int(exactly: n)
    }

    var arrayValue: [TspValue]? {
        if case let .array(a) = self { return a }
        return nil
    }

    var objectValue: [String: TspValue]? {
        if case let .object(o) = self { return o }
        return nil
    }

    var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    subscript(_ key: String) -> TspValue? {
        if case let .object(o) = self { return o[key] }
        return nil
    }

    var estimatedBytes: Int {
        switch self {
        case .null, .bool, .number:
            return 8
        case let .string(s):
            return 16 + s.utf8.count
        case let .array(items):
            return items.reduce(16) { $0 + $1.estimatedBytes }
        case let .object(dict):
            return dict.reduce(24) { $0 + $1.key.utf8.count + $1.value.estimatedBytes }
        }
    }

    /// Returns the lowercased 64-character ASCII hex blob ID if `string` is a SHA-256 hex ID, else `nil`.
    /// Checks `utf8.count == 64` and ASCII hex bytes first so non-ID strings never allocate.
    static func normalizedBlobID(from string: String) -> String? {
        let utf8 = string.utf8
        guard utf8.count == 64 else { return nil }
        var hasUppercase = false
        for byte in utf8 {
            if (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66) {
                continue
            } else if byte >= 0x41 && byte <= 0x46 {
                hasUppercase = true
            } else {
                return nil
            }
        }
        return hasUppercase ? string.lowercased() : string
    }

    func collectReferencedBlobIDs(into result: inout Set<String>) {
        switch self {
        case let .string(string):
            if let id = Self.normalizedBlobID(from: string) {
                result.insert(id)
            }
        case let .array(values):
            for value in values {
                value.collectReferencedBlobIDs(into: &result)
            }
        case let .object(values):
            for value in values.values {
                value.collectReferencedBlobIDs(into: &result)
            }
        case .null, .bool, .number:
            break
        }
    }

    static func parseJSON(_ data: Data) throws -> TspValue {
        let obj = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        return fromFoundation(obj)
    }

    static func fromFoundation(_ raw: Any) -> TspValue {
        switch raw {
        case is NSNull:
            return .null
        #if canImport(Darwin)
        case let num as NSNumber:
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(num.boolValue)
            }
            return .number(num.doubleValue)
        #else
        // corelibs bridges NSNumber 0/1 to Bool, so `as Bool` would turn `"v":[1]` into `true`.
        case let num as NSNumber:
            if type(of: num) == linuxBooleanNumberType {
                return .bool(num.boolValue)
            }
            return .number(num.doubleValue)
        #endif
        case let str as String:
            return .string(str)
        case let arr as [Any]:
            return .array(arr.map(fromFoundation))
        case let dict as [String: Any]:
            var out: [String: TspValue] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                out[k] = fromFoundation(v)
            }
            return .object(out)
        default:
            return .null
        }
    }

    #if !canImport(Darwin)
    private static let linuxBooleanNumberType = type(of: NSNumber(value: true))
    #endif

    func toFoundation() -> Any {
        switch self {
        case .null:
            return NSNull()
        case let .bool(b):
            return b
        case let .number(n):
            if n.isFinite, n.rounded() == n, let exact = Int(exactly: n) {
                return exact
            }
            return n
        case let .string(s):
            return s
        case let .array(arr):
            return arr.map { $0.toFoundation() }
        case let .object(dict):
            var out: [String: Any] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                out[k] = v.toFoundation()
            }
            return out
        }
    }

    func toJSONData() throws -> Data {
        try JSONSerialization.data(withJSONObject: toFoundation(), options: [.withoutEscapingSlashes])
    }
}
/// Parsed single TSP APC message (everything after `ESC _ tsp;` and before ST).
nonisolated struct TspMessage: Equatable, Sendable {
    let verb: String
    let params: [(String, String)]
    let body: Data

    static func == (lhs: TspMessage, rhs: TspMessage) -> Bool {
        lhs.verb == rhs.verb
            && lhs.body == rhs.body
            && lhs.params.count == rhs.params.count
            && zip(lhs.params, rhs.params).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    }

    func param(_ key: String) -> String? {
        params.first(where: { $0.0 == key })?.1
    }
}

/// Wire framing helpers matching TSP v1 §2.1–§2.5.
nonisolated enum TspWire {
    /// Maximum bytes after `ESC _` in a single APC string (§2.1).
    static let maxSingleApcBytes = 262_144
    /// Advertised chunk boundary in `hello` (§2.1).
    static let advertisedApcBytes = 65_536
    /// Maximum encoded/reassembled bytes in one producer message (§2.4).
    static let maxMessageReassembledBytes = 24 * 1024 * 1024

    private static func isKeyByte(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) // A-Z
            || (b >= 0x61 && b <= 0x7A) // a-z
            || (b >= 0x30 && b <= 0x39) // 0-9
            || b == 0x5F // _
            || b == 0x2D // -
    }

    private static func isValueByte(_ b: UInt8) -> Bool {
        (b >= 0x21 && b <= 0x3A) || (b >= 0x3C && b <= 0x7E)
    }

    private static func parseParam(_ seg: Data.SubSequence) -> (String, String)? {
        guard let eq = seg.firstIndex(of: 0x3D) else { return nil } // '='
        let keySlice = seg[seg.startIndex..<eq]
        guard !keySlice.isEmpty, keySlice.allSatisfy(isKeyByte) else { return nil }
        let valStart = seg.index(after: eq)
        let valSlice = seg[valStart..<seg.endIndex]
        guard valSlice.allSatisfy(isValueByte) else { return nil }
        return (
            String(decoding: keySlice, as: UTF8.self),
            String(decoding: valSlice, as: UTF8.self)
        )
    }

    /// Exact TSP §2.2 splitting & parameter parsing algorithm.
    /// Input is the raw bytes immediately following `tsp;`.
    static func split(_ afterTspSemi: Data) -> TspMessage? {
        guard !afterTspSemi.isEmpty else { return nil }
        let bytes = afterTspSemi
        guard let semi = bytes.firstIndex(of: 0x3B) else {
            return TspMessage(
                verb: String(decoding: bytes, as: UTF8.self),
                params: [],
                body: Data()
            )
        }
        if semi == bytes.startIndex { return nil }
        let verb = String(decoding: bytes[bytes.startIndex..<semi], as: UTF8.self)
        var params: [(String, String)] = []
        var pos = bytes.index(after: semi)
        let isFrameVerb = (verb == "f")
        while pos < bytes.endIndex, let nextSemi = bytes[pos...].firstIndex(of: 0x3B) {
            let seg = bytes[pos..<nextSemi]
            guard let pair = parseParam(seg) else { break }
            // Frame verbs (`f`) only define chunking params `c` and `m` (§2.4);
            // stopping on unknown keys prevents a mid-string chunk boundary like `k=v;` from being eaten.
            if isFrameVerb && pair.0 != "c" && pair.0 != "m" { break }
            params.append(pair)
            pos = bytes.index(after: nextSemi)
        }
        return TspMessage(verb: verb, params: params, body: Data(bytes[pos...]))
    }

    static func payload(_ message: TspMessage) -> Data {
        var result = Data(message.verb.utf8)
        for (key, value) in message.params {
            result.append(0x3B)
            result.append(contentsOf: key.utf8)
            result.append(0x3D)
            result.append(contentsOf: value.utf8)
        }
        if !message.body.isEmpty {
            result.append(0x3B)
            result.append(message.body)
        }
        return result
    }

    /// Encode a Terminal → Program TSP APC sequence: `ESC _ tsp;<verb>;<json> ESC \`.
    static func encode(verb: String, payload: [String: TspValue]) -> Data? {
        guard let json = try? TspValue.object(payload).toJSONData() else { return nil }
        return encode(verb: verb, jsonData: json)
    }

    static func encode(verb: String, jsonData: Data) -> Data {
        var out = Data()
        out.reserveCapacity(10 + verb.utf8.count + jsonData.count)
        out.append(0x1B) // ESC
        out.append(0x5F) // _
        out.append(contentsOf: "tsp;".utf8)
        out.append(contentsOf: verb.utf8)
        out.append(0x3B) // ;
        out.append(jsonData)
        out.append(0x1B) // ESC
        out.append(0x5C) // \
        return out
    }
}

/// Result of feeding one split TSP wire message into `TspReassembler`.
struct TspReassemblerOutput: Equatable, Sendable {
    var errorMessage: String?
    var completeMessage: TspMessage?
}

/// Chunk reassembler state machine per TSP v1 §2.4 (one per pane).
final class TspReassembler {
    private struct Pending {
        let verb: String
        let chunkId: String
        let params: [(String, String)]
        var body: Data
        var poisoned: Bool
    }

    private var pending: Pending?

    func reset() {
        pending = nil
    }

    func feed(_ msg: TspMessage) -> TspReassemblerOutput {
        let chunkId = msg.param("c")
        let more = msg.param("m") == "1"

        var errorMsg: String?

        // Check if an existing pending sequence is interrupted.
        if let active = pending {
            let continues = chunkId == active.chunkId && msg.verb == active.verb
            if !continues {
                pending = nil
                if !active.poisoned {
                    errorMsg = "chunked \(active.verb) message c=\(active.chunkId) dropped: interrupted"
                }
            }
        }

        guard let chunkId else {
            guard msg.body.count <= TspWire.maxMessageReassembledBytes else {
                return TspReassemblerOutput(errorMessage: "TSP message exceeds 24 MiB", completeMessage: nil)
            }
            return TspReassemblerOutput(errorMessage: errorMsg, completeMessage: msg)
        }

        let limit = TspWire.maxMessageReassembledBytes

        if var active = pending {
            // Continuing an existing chunked sequence.
            if active.poisoned {
                if !more {
                    pending = nil
                }
                return TspReassemblerOutput(errorMessage: nil, completeMessage: nil)
            }
            if msg.body.count > limit - active.body.count {
                active.body.removeAll(keepingCapacity: false)
                active.poisoned = true
                if more {
                    pending = active
                } else {
                    pending = nil
                }
                return TspReassemblerOutput(
                    errorMessage: "chunked \(active.verb) message c=\(active.chunkId) dropped: over \(limit) bytes",
                    completeMessage: nil
                )
            }
            active.body.append(msg.body)
            if more {
                pending = active
                return TspReassemblerOutput(errorMessage: nil, completeMessage: nil)
            } else {
                pending = nil
                let completed = TspMessage(
                    verb: active.verb,
                    params: active.params,
                    body: active.body
                )
                return TspReassemblerOutput(errorMessage: nil, completeMessage: completed)
            }
        } else {
            // Starting a new chunked sequence (or a 1-chunk sequence with c= and no m=1).
            let keptParams = msg.params.filter { $0.0 != "c" && $0.0 != "m" }
            if msg.body.count > limit {
                if more {
                    pending = Pending(
                        verb: msg.verb,
                        chunkId: chunkId,
                        params: keptParams,
                        body: Data(),
                        poisoned: true
                    )
                }
                return TspReassemblerOutput(
                    errorMessage: "chunked \(msg.verb) message c=\(chunkId) dropped: over \(limit) bytes",
                    completeMessage: nil
                )
            }
            if more {
                pending = Pending(
                    verb: msg.verb,
                    chunkId: chunkId,
                    params: keptParams,
                    body: msg.body,
                    poisoned: false
                )
                return TspReassemblerOutput(errorMessage: errorMsg, completeMessage: nil)
            } else {
                let completed = TspMessage(verb: msg.verb, params: keptParams, body: msg.body)
                return TspReassemblerOutput(errorMessage: errorMsg, completeMessage: completed)
            }
        }
    }
}
