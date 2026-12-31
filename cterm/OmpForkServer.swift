#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif
import Dispatch
import Foundation

#if canImport(Darwin) || canImport(Musl)
nonisolated private let forkStreamSocketType: Int32 = SOCK_STREAM
#else
nonisolated private let forkStreamSocketType: Int32 = Int32(SOCK_STREAM.rawValue)
#endif

nonisolated private func forkConfigureNoSigPipe(_ fd: Int32) {
    #if canImport(Darwin)
    var one: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
    #endif
}

nonisolated private func forkSend(_ fd: Int32, _ pointer: UnsafeRawPointer, _ length: Int) -> Int {
    #if canImport(Darwin)
    Darwin.send(fd, pointer, length, 0)
    #elseif canImport(Musl)
    Musl.send(fd, pointer, length, Int32(MSG_NOSIGNAL))
    #else
    Glibc.send(fd, pointer, length, Int32(MSG_NOSIGNAL))
    #endif
}

/// Parses iTerm2 `OSC 1337;SetUserVar=<key>=<base64>` payloads.
nonisolated enum OmpUserVar {
    static func parse(_ data: Data) -> (key: String, value: String)? {
        guard let text = String(data: data, encoding: .utf8),
              let eq = text.firstIndex(of: "=") else { return nil }
        let key = String(text[..<eq])
        guard !key.isEmpty else { return nil }
        let encoded = String(text[text.index(after: eq)...])
        if encoded.isEmpty {
            return (key, "")
        }
        guard let decoded = Data(base64Encoded: encoded, options: [.ignoreUnknownCharacters]),
              let value = String(data: decoded, encoding: .utf8) else { return nil }
        return (key, value)
    }
}

/// Builds the shell input line typed into a freshly spawned login shell to fork an `omp` session.
nonisolated enum OmpForkCommand {
    /// Returns a POSIX-quoted `omp --fork <sessionFile>` command line with a leading space
    /// (to avoid polluting history when `HIST_IGNORE_SPACE` is enabled) and trailing newline.
    static func shellCommand(sessionFile: String, executable: String = "omp") -> String {
        " \(shellQuote(executable)) --fork \(shellQuote(sessionFile))\n"
    }

    static func shellQuote(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }
}

nonisolated struct OmpForkRequest: Sendable, Equatable {
    let id: Int
    let block: Int
    let openInNewTab: Bool
    let direction: String?
}

nonisolated enum OmpForkResponse: Sendable, Equatable {
    case ok(block: Int, tab: Int?)
    case error(kind: String, message: String)
}

/// 4-byte little-endian length-prefixed JSON wire codec of omp's pane socket (`TERN_PANE_SOCKET`).
nonisolated enum OmpForkWire {
    static let maxFrameBytes = 1_048_576

    static func encodeFrame(_ object: [String: Any]) -> Data {
        let json = (try? JSONSerialization.data(withJSONObject: object, options: [])) ?? Data("{}".utf8)
        var lengthLE = UInt32(json.count).littleEndian
        var framed = Data(capacity: 4 + json.count)
        withUnsafeBytes(of: &lengthLE) { framed.append(contentsOf: $0) }
        framed.append(json)
        return framed
    }

    static func welcomeFrame() -> Data {
        encodeFrame(["welcome": ["ops": ["fork"]]])
    }

    static func responseFrame(id: Int, response: OmpForkResponse) -> Data {
        let body: [String: Any]
        switch response {
        case .ok(let block, let tab):
            var ok: [String: Any] = ["block": block]
            if let tab { ok["tab"] = tab }
            body = ["ok": ok]
        case .error(let kind, let message):
            body = ["error": ["kind": kind, "message": message]]
        }
        return encodeFrame(["id": id, "fork": body])
    }

    enum ParsedMessage: Equatable {
        case hello
        case fork(OmpForkRequest)
        case error(id: Int, kind: String, message: String)
        case ignore
        case drop
    }

    private enum JSONValue: Decodable {
        case bool(Bool)
        case int(Int)
        case double(Double)
        case string(String)
        case object([String: JSONValue])
        case array([JSONValue])
        case null

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() {
                self = .null
            } else if let b = try? container.decode(Bool.self) {
                self = .bool(b)
            } else if let i = try? container.decode(Int.self) {
                self = .int(i)
            } else if let d = try? container.decode(Double.self) {
                self = .double(d)
            } else if let s = try? container.decode(String.self) {
                self = .string(s)
            } else if let o = try? container.decode([String: JSONValue].self) {
                self = .object(o)
            } else if let a = try? container.decode([JSONValue].self) {
                self = .array(a)
            } else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
            }
        }

        var exactInt: Int? {
            switch self {
            case .int(let i):
                return i
            case .double(let d):
                return Int(exactly: d)
            default:
                return nil
            }
        }

        var boolValue: Bool? {
            if case .bool(let b) = self { return b }
            return nil
        }

        var stringValue: String? {
            if case .string(let s) = self { return s }
            return nil
        }

        var objectValue: [String: JSONValue]? {
            if case .object(let o) = self { return o }
            return nil
        }
    }

    static func parseClientFrame(_ payload: Data) -> ParsedMessage {
        guard let decoded = try? JSONDecoder().decode(JSONValue.self, from: payload),
              let dict = decoded.objectValue else {
            return .drop
        }
        if dict["hello"] != nil {
            return .hello
        }
        guard let id = dict["id"]?.exactInt else {
            // Known ops without an id are malformed; unknown message shapes are skipped.
            if dict["fork"] != nil || dict["browser"] != nil || dict["stencil"] != nil {
                return .drop
            }
            return .ignore
        }
        guard let forkVal = dict["fork"] else {
            return .error(id: id, kind: "unsupported", message: "cTerm only supports the fork op")
        }
        guard let forkDict = forkVal.objectValue,
              let block = forkDict["block"]?.exactInt,
              block > 0 else {
            return .error(id: id, kind: "invalid", message: "fork requires a positive integer block id")
        }
        let openInNewTab = forkDict["tab"]?.boolValue ?? false
        let direction = forkDict["dir"]?.stringValue
        return .fork(OmpForkRequest(
            id: id,
            block: block,
            openInNewTab: openInNewTab,
            direction: direction
        ))
    }
}

/// Lightweight Unix-domain socket server implementing omp's pane-socket (`TERN_PANE_SOCKET`) fork op
/// so `omp`'s `/fork`, `/fork pane`, and `/fork window` open new panes/tabs natively in `cterm`.
nonisolated final class OmpForkServer: @unchecked Sendable {
    enum ServerError: LocalizedError {
        case socketPathTooLong(String)
        case syscallFailed(String, Int32)

        var errorDescription: String? {
            switch self {
            case .socketPathTooLong(let path):
                return "Fork socket path is too long: \(path)"
            case .syscallFailed(let name, let code):
                return "Fork socket \(name) failed: \(String(cString: strerror(code)))"
            }
        }
    }

    let socketPath: String
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let queue: DispatchQueue
    private let asyncHandler: @Sendable (OmpForkRequest, @escaping @Sendable (OmpForkResponse) -> Void) -> Void
    private var listenFD: Int32 = -1
    private var didBindSocket = false
    private var acceptSource: DispatchSourceRead?
    private var clients: [Int32: ClientConnection] = [:]

    private final class ClientConnection: @unchecked Sendable {
        let fd: Int32
        let readSource: DispatchSourceRead
        var buffer = Data()
        var closed = false

        init(fd: Int32, readSource: DispatchSourceRead) {
            self.fd = fd
            self.readSource = readSource
        }
    }

    init(
        socketPath: String = OmpForkServer.defaultSocketPath(),
        asyncHandler: @escaping @Sendable (OmpForkRequest, @escaping @Sendable (OmpForkResponse) -> Void) -> Void
    ) {
        let q = DispatchQueue(label: "com.cmlad.cterm.omp-fork")
        q.setSpecific(key: queueKey, value: 1)
        self.queue = q
        self.socketPath = socketPath
        self.asyncHandler = asyncHandler
    }

    convenience init(
        socketPath: String = OmpForkServer.defaultSocketPath(),
        handler: @escaping @MainActor @Sendable (OmpForkRequest) -> OmpForkResponse
    ) {
        self.init(socketPath: socketPath) { request, reply in
            Task { @MainActor in
                reply(handler(request))
            }
        }
    }

    deinit {
        stop()
    }

    static func defaultSocketPath() -> String {
        ephemeralSocketPath()
    }

    /// Stable path for the default local cTerm instance so `TERN_PANE_SOCKET` baked into
    /// long-lived `cterm-mux` panes survives `cTerm.app` relaunches. Isolated (`--no-activate`)
    /// and non-default mux instances use a PID-scoped temp socket so they never disturb the live app.
    static func socketPath(for endpoint: MuxEndpoint?, isolated: Bool) -> String {
        guard !isolated, let endpoint, endpoint.isDefault else {
            return ephemeralSocketPath()
        }
        let candidate = (endpoint.parentDirectory as NSString).appendingPathComponent("fork-v1.sock")
        // macOS sockaddr_un.sun_path holds 104 bytes including trailing NUL.
        if candidate.utf8.count <= 96 {
            return candidate
        }
        #if CTERM_DEV
        return "/tmp/cterm-dev-fork-\(getuid()).sock"
        #else
        return "/tmp/cterm-fork-\(getuid()).sock"
        #endif
    }

    /// Fork socket path owned by `cterm-mux` itself (works on both local macOS and remote Linux/macOS hosts).
    /// Uses `mux-fork-v1.sock` so it never collides with the GUI's legacy `fork-v1.sock`.
    static func muxSocketPath(for endpoint: MuxEndpoint) -> String {
        if endpoint.isDefault {
            let candidate = (endpoint.parentDirectory as NSString).appendingPathComponent("mux-fork-v1.sock")
            if candidate.utf8.count <= 96 {
                return candidate
            }
            #if CTERM_DEV
            return "/tmp/cterm-dev-mux-fork-\(getuid()).sock"
            #else
            return "/tmp/cterm-mux-fork-\(getuid()).sock"
            #endif
        }
        let candidate = endpoint.path + ".fork"
        if candidate.utf8.count <= 96 {
            return candidate
        }
        // Stable deterministic fallback so adopted panes keep working across coordinator restarts.
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in endpoint.path.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(format: "/tmp/cterm-mux-fork-%u-%016llx.sock", getuid(), hash)
    }

    static func ephemeralSocketPath() -> String {
        let name = "cterm-fork-\(getpid()).sock"
        let tempCandidate = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(name).path
        // macOS sockaddr_un.sun_path holds 104 bytes including trailing NUL.
        if tempCandidate.utf8.count <= 96 {
            return tempCandidate
        }
        return "/tmp/cterm-fork-\(getuid())-\(getpid()).sock"
    }

    func start() throws {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            throw ServerError.socketPathTooLong(socketPath)
        }

        let parentDir = (socketPath as NSString).deletingLastPathComponent
        if !parentDir.isEmpty && parentDir != "/" {
            try? FileManager.default.createDirectory(
                atPath: parentDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }

        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { dst in
                for (i, b) in pathBytes.enumerated() { dst[i] = b }
            }
        }
        let pathOffset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path) ?? MemoryLayout<sa_family_t>.size
        let addrLen = socklen_t(pathOffset + pathBytes.count)

        var existingStat = stat()
        if lstat(socketPath, &existingStat) == 0 {
            guard (existingStat.st_mode & S_IFMT) == S_IFSOCK else {
                throw ServerError.syscallFailed("bind", EEXIST)
            }
            let probeFD = socket(AF_UNIX, forkStreamSocketType, 0)
            if probeFD >= 0 {
                Self.configureFD(probeFD)
                let probeResult = withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        connect(probeFD, $0, addrLen)
                    }
                }
                let probeErr = errno
                close(probeFD)
                if probeResult == 0 || probeErr == EINPROGRESS {
                    throw ServerError.syscallFailed("bind", EADDRINUSE)
                }
            }
            unlink(socketPath)
        }

        let fd = socket(AF_UNIX, forkStreamSocketType, 0)
        guard fd >= 0 else { throw ServerError.syscallFailed("socket", errno) }
        Self.configureFD(fd)

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, addrLen)
            }
        }
        guard bindResult == 0 else {
            let err = errno
            close(fd)
            throw ServerError.syscallFailed("bind", err)
        }
        chmod(socketPath, 0o600)
        guard listen(fd, 16) == 0 else {
            let err = errno
            close(fd)
            unlink(socketPath)
            throw ServerError.syscallFailed("listen", err)
        }

        queue.sync {
            self.listenFD = fd
            self.didBindSocket = true
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in
                self?.acceptPendingClients()
            }
            source.setCancelHandler {
                close(fd)
            }
            self.acceptSource = source
            source.resume()
        }
    }

    func stop() {
        let body = {
            for (_, client) in self.clients {
                if !client.closed {
                    client.closed = true
                    client.readSource.cancel()
                }
            }
            self.clients.removeAll()
            if let acceptSource = self.acceptSource {
                self.acceptSource = nil
                self.listenFD = -1
                acceptSource.cancel()
            } else if self.listenFD >= 0 {
                close(self.listenFD)
                self.listenFD = -1
            }
            if self.didBindSocket {
                self.didBindSocket = false
                unlink(self.socketPath)
            }
        }
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            body()
        } else {
            queue.sync(execute: body)
        }
    }

    private func acceptPendingClients() {
        while listenFD >= 0 {
            let clientFD = accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { break }
                break
            }
            Self.configureFD(clientFD)
            forkConfigureNoSigPipe(clientFD)

            let source = DispatchSource.makeReadSource(fileDescriptor: clientFD, queue: queue)
            let conn = ClientConnection(fd: clientFD, readSource: source)
            clients[clientFD] = conn
            source.setEventHandler { [weak self] in
                self?.readClient(fd: clientFD)
            }
            source.setCancelHandler {
                close(clientFD)
            }
            source.resume()
        }
    }

    private func readClient(fd: Int32) {
        guard let conn = clients[fd], !conn.closed else { return }
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n > 0 {
                conn.buffer.append(chunk, count: n)
                if !drainFrames(for: conn) {
                    closeClient(fd: fd)
                    return
                }
                continue
            }
            if n == 0 {
                closeClient(fd: fd)
                return
            }
            if errno == EAGAIN || errno == EWOULDBLOCK { return }
            if errno == EINTR { continue }
            closeClient(fd: fd)
            return
        }
    }

    private func drainFrames(for conn: ClientConnection) -> Bool {
        while !conn.closed && conn.buffer.count >= 4 {
            let len: UInt32 = conn.buffer.withUnsafeBytes { raw in
                let b0 = UInt32(raw[0])
                let b1 = UInt32(raw[1]) << 8
                let b2 = UInt32(raw[2]) << 16
                let b3 = UInt32(raw[3]) << 24
                return b0 | b1 | b2 | b3
            }
            if Int(len) > OmpForkWire.maxFrameBytes {
                return false
            }
            let total = 4 + Int(len)
            guard conn.buffer.count >= total else { break }
            let base = conn.buffer.startIndex
            let payload = Data(conn.buffer[(base + 4)..<(base + total)])
            conn.buffer.removeFirst(total)
            if conn.buffer.isEmpty { conn.buffer = Data() }
            handleFrame(payload, conn: conn)
        }
        return true
    }

    private func handleFrame(_ payload: Data, conn originalConn: ClientConnection) {
        let clientFD = originalConn.fd
        switch OmpForkWire.parseClientFrame(payload) {
        case .hello:
            writeAll(OmpForkWire.welcomeFrame(), to: clientFD)
        case .ignore:
            break
        case .drop:
            closeClient(fd: clientFD)
        case .error(let id, let kind, let message):
            let reply = OmpForkWire.responseFrame(id: id, response: .error(kind: kind, message: message))
            writeAll(reply, to: clientFD)
        case .fork(let request):
            let handler = self.asyncHandler
            handler(request) { [weak self, weak originalConn] response in
                guard let self, let originalConn else { return }
                let reply = OmpForkWire.responseFrame(id: request.id, response: response)
                self.queue.async {
                    guard let current = self.clients[clientFD],
                          current === originalConn,
                          !current.closed else { return }
                    self.writeAll(reply, to: clientFD)
                }
            }
        }
    }

    private func writeAll(_ data: Data, to fd: Int32) {
        guard let conn = clients[fd], !conn.closed else { return }
        var offset = 0
        while offset < data.count {
            let written = data.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return forkSend(fd, base.advanced(by: offset), data.count - offset)
            }
            if written > 0 {
                offset += written
            } else if written < 0, errno == EINTR {
                continue
            } else if written < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                // Socket buffers are 64KB+ and fork replies are <200 bytes; brief poll avoids dropping.
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                if poll(&pfd, 1, 1000) <= 0 {
                    closeClient(fd: fd)
                    return
                }
            } else {
                closeClient(fd: fd)
                return
            }
        }
    }

    private func closeClient(fd: Int32) {
        guard let conn = clients.removeValue(forKey: fd), !conn.closed else { return }
        conn.closed = true
        conn.readSource.cancel()
    }

    private static func configureFD(_ fd: Int32) {
        let fdFlags = fcntl(fd, F_GETFD)
        if fdFlags >= 0 { _ = fcntl(fd, F_SETFD, fdFlags | FD_CLOEXEC) }
        let flFlags = fcntl(fd, F_GETFL)
        if flFlags >= 0 { _ = fcntl(fd, F_SETFL, flFlags | O_NONBLOCK) }
    }
}
