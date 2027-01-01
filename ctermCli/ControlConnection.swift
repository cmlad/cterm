import Darwin
import Foundation

nonisolated enum CliLimits {
    static let maxTimeoutSeconds: Double = 86_400 * 365
    static let maxIdleMs: Int = 86_400_000 * 365
}

private func cliMonotonicNowNs() -> UInt64 {
    var ts = timespec()
    clock_gettime(CLOCK_MONOTONIC, &ts)
    return UInt64(max(0, ts.tv_sec)) &* 1_000_000_000 &+ UInt64(max(0, ts.tv_nsec))
}

private func cliDeadlineNs(afterSeconds seconds: Double) -> UInt64 {
    let clamped = min(max(0.001, seconds), CliLimits.maxTimeoutSeconds)
    let deltaNs = UInt64((clamped * 1_000_000_000.0).rounded())
    let (sum, overflow) = cliMonotonicNowNs().addingReportingOverflow(deltaNs)
    return overflow ? UInt64.max : sum
}

private func cliDeadlineNs(afterMilliseconds ms: Int) -> UInt64 {
    let clamped = min(max(1, ms), CliLimits.maxIdleMs)
    let (deltaNs, mulOverflow) = UInt64(clamped).multipliedReportingOverflow(by: 1_000_000)
    if mulOverflow { return UInt64.max }
    let (sum, addOverflow) = cliMonotonicNowNs().addingReportingOverflow(deltaNs)
    return addOverflow ? UInt64.max : sum
}

nonisolated(unsafe) private var cliSignalWriteFD: Int32 = -1

private func cliSignalHandler(_ sig: Int32) {
    let fd = cliSignalWriteFD
    if fd >= 0 {
        var byte = UInt8(truncatingIfNeeded: sig)
        _ = write(fd, &byte, 1)
    }
}

private final class SignalPipe {
    let readFD: Int32
    let writeFD: Int32

    init?() {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { return nil }
        for fd in fds {
            let fl = fcntl(fd, F_GETFL)
            if fl >= 0 { _ = fcntl(fd, F_SETFL, fl | O_NONBLOCK) }
            let fdfl = fcntl(fd, F_GETFD)
            if fdfl >= 0 { _ = fcntl(fd, F_SETFD, fdfl | FD_CLOEXEC) }
        }
        readFD = fds[0]
        writeFD = fds[1]
        cliSignalWriteFD = writeFD
        _ = signal(SIGINT, cliSignalHandler)
        _ = signal(SIGTERM, cliSignalHandler)
    }

    func drainSignal() -> Int32? {
        var byte: UInt8 = 0
        var last: Int32?
        while read(readFD, &byte, 1) == 1 {
            last = Int32(byte)
        }
        return last
    }

    deinit {
        _ = signal(SIGINT, SIG_DFL)
        _ = signal(SIGTERM, SIG_DFL)
        cliSignalWriteFD = -1
        close(readFD)
        close(writeFD)
    }
}

nonisolated func cliTerminalWindowSize(fd: Int32 = STDIN_FILENO) -> MuxPaneSize {
    var rows: UInt16 = 0
    var cols: UInt16 = 0
    guard cterm_tty_winsize(fd, &rows, &cols) == 0 else { return .initial }
    return MuxPaneSize(
        rows: rows,
        columns: cols,
        cellWidthPixels: MuxPaneSize.initial.cellWidthPixels,
        cellHeightPixels: MuxPaneSize.initial.cellHeightPixels,
        cellWidthPoints: MuxPaneSize.initial.cellWidthPoints,
        cellHeightPoints: MuxPaneSize.initial.cellHeightPoints
    )
}

nonisolated func cliWriteAllFD(_ fd: Int32, _ data: Data) throws {
    guard !data.isEmpty else { return }
    try data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var offset = 0
        while offset < raw.count {
            let written = write(fd, base.advanced(by: offset), raw.count - offset)
            if written > 0 {
                offset += written
            } else if written < 0, errno == EINTR {
                continue
            } else if written < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                _ = poll(&pfd, 1, 50)
            } else {
                throw ControlConnectionError.io(errno)
            }
        }
    }
}

private final class NonBlockingStdoutQueue {
    private let fd: Int32
    private let origFlags: Int32
    private var buffer = Data()
    private var offset = 0
    private(set) var brokenPipe = false

    static let backpressureLimit = 1024 * 1024

    var pendingBytes: Int { buffer.count - offset }
    var isBackpressured: Bool { pendingBytes >= Self.backpressureLimit }

    init(fd: Int32 = STDOUT_FILENO) {
        self.fd = fd
        self.origFlags = fcntl(fd, F_GETFL)
        if origFlags >= 0 {
            _ = fcntl(fd, F_SETFL, origFlags | O_NONBLOCK)
        }
    }

    deinit {
        if origFlags >= 0 {
            _ = fcntl(fd, F_SETFL, origFlags)
        }
    }

    func append(_ data: Data) {
        guard !data.isEmpty, !brokenPipe else { return }
        if offset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            offset = 0
        }
        buffer.append(data)
    }

    func flushOnce() throws {
        while offset < buffer.count && !brokenPipe {
            let written: Int = buffer.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return 0 }
                return write(fd, base.advanced(by: offset), buffer.count - offset)
            }
            if written > 0 {
                offset += written
                if offset == buffer.count {
                    buffer.removeAll(keepingCapacity: true)
                    offset = 0
                } else if offset >= 65536, offset * 2 >= buffer.count {
                    buffer.removeFirst(offset)
                    offset = 0
                }
                continue
            }
            if written < 0, errno == EINTR { continue }
            if written < 0, errno == EAGAIN || errno == EWOULDBLOCK { return }
            if written < 0, errno == EPIPE {
                brokenPipe = true
                buffer.removeAll(keepingCapacity: false)
                offset = 0
                return
            }
            throw ControlConnectionError.io(errno)
        }
    }
}

private final class NonBlockingSocketWriteQueue {
    private var buffer = Data()
    private var offset = 0
    private(set) var broken = false

    static let backpressureLimit = 256 * 1024

    var pendingBytes: Int { buffer.count - offset }
    var isBackpressured: Bool { pendingBytes >= Self.backpressureLimit }

    func takePending() -> Data {
        guard offset < buffer.count else { return Data() }
        let remaining = Data(buffer[offset...])
        buffer.removeAll(keepingCapacity: false)
        offset = 0
        return remaining
    }

    func append(_ data: Data) {
        guard !data.isEmpty, !broken else { return }
        if offset > 0 && offset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            offset = 0
        }
        buffer.append(data)
    }

    func flushOnce(fd: Int32) {
        guard fd >= 0, !broken else { return }
        while offset < buffer.count {
            let remaining = buffer.count - offset
            let written: Int = buffer.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.send(fd, base.advanced(by: offset), remaining, 0)
            }
            if written > 0 {
                offset += written
                continue
            }
            if written < 0 && errno == EINTR { continue }
            if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { break }
            broken = true
            return
        }
        if offset == buffer.count {
            buffer.removeAll(keepingCapacity: buffer.count <= 65536)
            offset = 0
        } else if offset >= 65536 {
            buffer.removeFirst(offset)
            offset = 0
        }
    }
}

nonisolated enum ControlConnectionError: LocalizedError {
    case connectFailed(String)
    case protocolError(String)
    case daemonUnsupported(String)
    case serverError(code: String, message: String)
    case captureFailed(String)
    case disconnected(String)
    case timeout(String)
    case interrupted(Int32)
    case io(Int32)

    var errorDescription: String? {
        switch self {
        case .connectFailed(let msg): msg
        case .protocolError(let msg): msg
        case .daemonUnsupported(let msg): msg
        case .serverError(_, let msg): msg
        case .captureFailed(let msg): msg
        case .disconnected(let msg): msg
        case .timeout(let msg): msg
        case .interrupted(let sig): "Interrupted by signal \(sig)."
        case .io(let code): String(cString: strerror(code))
        }
    }
}

nonisolated enum OneshotOutputMode {
    case normalized
    case raw
    case screen
}

nonisolated struct OneshotResult {
    let exitCode: Int32
    let output: Data
    let timedOut: Bool
}

nonisolated enum WaitCondition: Equatable {
    case exit
    case prompt
    case output
    case idle(ms: Int)
}

nonisolated struct WaitOutcome {
    let exitCode: Int32
    let reason: String
    let paneExitStatus: Int32?
}

nonisolated struct FileTransferResult {
    let localPath: String
    let remotePath: String
    let bytes: UInt64
}

nonisolated final class ControlConnection {
    private let resolvedHost: ResolvedHost
    private var sockFD: Int32 = -1
    private var proxyStderrFD: Int32 = -1
    private var proxyPID: pid_t = -1
    private var stderrBuffer = Data()
    private var decoder = MuxFrameDecoder()
    private var pendingControlMessages: [MuxMessage] = []
    private var pendingStreamFrames: [MuxFrame] = []
    private var eofReached = false
    private let maxStderrBytes = 8192

    private(set) var serverBuild: String?
    private(set) var serverCapabilities: Set<String> = []

    init(
        host: ResolvedHost,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        self.resolvedHost = host
        do {
            try openTransport(environment: environment)
            try performHandshake()
        } catch {
            close()
            throw error
        }
    }

    deinit {
        close()
    }

    func close() {
        if sockFD >= 0 {
            _ = shutdown(sockFD, Int32(SHUT_RDWR))
            _ = Darwin.close(sockFD)
            sockFD = -1
        }
        if proxyStderrFD >= 0 {
            _ = Darwin.close(proxyStderrFD)
            proxyStderrFD = -1
        }
        if proxyPID > 0 {
            let pid = proxyPID
            proxyPID = -1
            var status: Int32 = 0
            if waitpid(pid, &status, WNOHANG) == 0 {
                _ = kill(pid, SIGTERM)
                var reaped = false
                for _ in 0..<50 {
                    if waitpid(pid, &status, WNOHANG) != 0 {
                        reaped = true
                        break
                    }
                    usleep(10_000)
                }
                if !reaped {
                    _ = kill(pid, SIGKILL)
                    _ = waitpid(pid, &status, 0)
                }
            }
        }
    }

    var defaultLocalForkSocketPath: String? {
        #if os(macOS)
        if case .local(let endpoint) = resolvedHost, endpoint.isDefault {
            let candidate = (endpoint.parentDirectory as NSString).appendingPathComponent("fork-v1.sock")
            if candidate.utf8.count <= 96 { return candidate }
            #if CTERM_DEV
            return "/tmp/cterm-dev-fork-\(getuid()).sock"
            #else
            return "/tmp/cterm-fork-\(getuid()).sock"
            #endif
        }
        #endif
        return nil
    }

    private func openTransport(environment: [String: String]) throws {
        switch resolvedHost {
        case .local(let endpoint):
            if endpoint.isDefault {
                let muxPath = Self.resolveLocalMuxExecutable()
                let argv = [muxPath, "proxy"]
                let cArgs: [UnsafePointer<CChar>?] = argv.map { UnsafePointer(strdup($0)) } + [nil]
                defer { for arg in cArgs { free(UnsafeMutablePointer(mutating: arg)) } }
                var sFD: Int32 = -1
                var eFD: Int32 = -1
                var pid: pid_t = -1
                let rc = cterm_spawn_stdio_proxy(cArgs, &sFD, &eFD, &pid)
                guard rc == 0 else {
                    throw ControlConnectionError.connectFailed(
                        "Could not start cterm-mux proxy at '\(muxPath)': \(String(cString: strerror(rc)))"
                    )
                }
                sockFD = sFD
                proxyStderrFD = eFD
                proxyPID = pid
            } else {
                sockFD = try Self.connectUnixSocketDirect(path: endpoint.path)
            }
        case .peer(let peerHost):
            let conn = try MuxPeerTransport.connect(peerHost, environment: environment)
            sockFD = conn.socketFD
            proxyStderrFD = conn.stderrFD
            proxyPID = conn.pid
        case .ssh(let sshHost):
            let remoteCmd = MuxSshRemoteScripts.proxyCommand(remoteOS: "Linux")
            var sFD: Int32 = -1
            var eFD: Int32 = -1
            var pid: pid_t = -1
            let rc = sshHost.withCString { hostC in
                remoteCmd.withCString { cmdC in
                    cterm_spawn_ssh_proxy(hostC, cmdC, &sFD, &eFD, &pid)
                }
            }
            guard rc == 0 else {
                throw ControlConnectionError.connectFailed(
                    "Could not start ssh proxy to \(sshHost): \(String(cString: strerror(rc)))"
                )
            }
            sockFD = sFD
            proxyStderrFD = eFD
            proxyPID = pid
        }
    }

    private static func resolveLocalMuxExecutable() -> String {
        let selfPath = MuxPeerTransport.resolvedSelfExecutablePath()
        let selfDir = (selfPath as NSString).deletingLastPathComponent
        // Inside cTerm.app/Contents/Helpers/cterm -> ../MacOS/cterm-mux
        return ((selfDir as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent("MacOS/cterm-mux")
    }

    private static func connectUnixSocketDirect(path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ControlConnectionError.io(errno) }
        var closeOnFailure = true
        defer {
            if closeOnFailure {
                _ = Darwin.close(fd)
            }
        }
        let fdFlags = fcntl(fd, F_GETFD)
        if fdFlags >= 0 { _ = fcntl(fd, F_SETFD, fdFlags | FD_CLOEXEC) }
        let stFlags = fcntl(fd, F_GETFL)
        if stFlags >= 0 { _ = fcntl(fd, F_SETFL, stFlags | O_NONBLOCK) }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw MuxProtocolError.invalidEndpoint("Unix socket path is too long")
        }
        withUnsafeMutablePointer(to: &address.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: bytes.count) { dst in
                for (i, b) in bytes.enumerated() { dst[i] = b }
            }
        }
        let pathOffset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path) ?? MemoryLayout<sa_family_t>.size
        let length = socklen_t(pathOffset + bytes.count)
        let rc = withUnsafePointer(to: address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, length)
            }
        }
        if rc < 0 {
            if errno == EINPROGRESS {
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let ready = poll(&pfd, 1, 5_000)
                if ready <= 0 {
                    throw ControlConnectionError.connectFailed("Timed out connecting to \(path)")
                }
                var soErr: Int32 = 0
                var len = socklen_t(MemoryLayout<Int32>.size)
                if getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len) < 0 || soErr != 0 {
                    throw ControlConnectionError.connectFailed(
                        "Could not connect to \(path): \(String(cString: strerror(soErr != 0 ? soErr : errno)))"
                    )
                }
            } else {
                throw ControlConnectionError.connectFailed(
                    "Could not connect to \(path): \(String(cString: strerror(errno)))"
                )
            }
        }
        closeOnFailure = false
        return fd
    }

    private func performHandshake() throws {
        try sendControl(.clientHello(major: MuxProtocolVersion.major))
        // Allow peer dials (cterm-net dial has a 20s deadline) to exit and report their
        // real DialError before the CLI times out the handshake.
        let helloTimeoutMs: Int = if case .peer = resolvedHost { 25_000 } else { 20_000 }
        let hello = try nextControlMessage(timeoutMs: helloTimeoutMs)
        guard case .serverHello(let major, _, let build, let capabilities) = hello else {
            if case .attachRejected(let err) = hello {
                throw ControlConnectionError.protocolError(err.message)
            }
            throw ControlConnectionError.protocolError("Unexpected handshake reply from cterm-mux.")
        }
        guard major == MuxProtocolVersion.major else {
            throw ControlConnectionError.daemonUnsupported(
                "Running cterm-mux speaks protocol \(major); this cterm CLI requires \(MuxProtocolVersion.major)."
            )
        }
        serverBuild = build
        serverCapabilities = Set(capabilities ?? [])
        guard serverCapabilities.contains(MuxCapability.control) else {
            let versionDesc = build ?? "an older cterm-mux"
            switch resolvedHost {
            case .peer(let host):
                throw ControlConnectionError.daemonUnsupported(
                    "\(host.name) is running \(versionDesc), which does not support the cterm control plane. Update and restart cterm-mux on \(host.name) itself."
                )
            case .ssh(let host):
                throw ControlConnectionError.daemonUnsupported(
                    "\(host) is running \(versionDesc), which does not support the cterm control plane. Restart the server on \(host) (File > Restart Server or 'cterm-mux stop')."
                )
            case .local:
                throw ControlConnectionError.daemonUnsupported(
                    "Local cterm-mux is running \(versionDesc), which does not support the cterm control plane. Restart it via File > Restart Server or 'cterm-mux stop'."
                )
            }
        }

        let reqID = UUID()
        try sendControl(.controlAttach(requestID: reqID))
        let reply = try awaitReply(requestID: reqID, timeoutMs: 10_000)
        guard case .controlOk = reply else {
            throw ControlConnectionError.protocolError("Unexpected controlAttach response.")
        }
    }

    // MARK: - Low-level framing & I/O

    private func writeAll(
        _ data: Data,
        timeoutMs: Int = 15_000,
        deadlineNs explicitDeadlineNs: UInt64? = nil,
        sigPipe: SignalPipe? = nil
    ) throws {
        guard sockFD >= 0 else { throw ControlConnectionError.disconnected(formattedDisconnectReason()) }
        let deadlineNs = explicitDeadlineNs ?? cliDeadlineNs(afterMilliseconds: timeoutMs)
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                if let sig = sigPipe?.drainSignal() {
                    throw ControlConnectionError.interrupted(sig)
                }
                let n = Darwin.send(sockFD, base.advanced(by: offset), raw.count - offset, 0)
                if n > 0 {
                    offset += n
                    continue
                }
                if n < 0, errno == EINTR { continue }
                if n < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                    let now = cliMonotonicNowNs()
                    if now >= deadlineNs {
                        throw ControlConnectionError.timeout("Timed out writing to cterm-mux.")
                    }
                    let remainingMs = Int32(min(UInt64(Int32.max), (deadlineNs - now) / 1_000_000 + 1))
                    var fds: [pollfd] = [pollfd(fd: sockFD, events: Int16(POLLOUT), revents: 0)]
                    let stderrIndex: Int?
                    if proxyStderrFD >= 0 {
                        stderrIndex = fds.count
                        fds.append(pollfd(fd: proxyStderrFD, events: Int16(POLLIN), revents: 0))
                    } else {
                        stderrIndex = nil
                    }
                    let sigIndex: Int?
                    if let sigPipe {
                        sigIndex = fds.count
                        fds.append(pollfd(fd: sigPipe.readFD, events: Int16(POLLIN), revents: 0))
                    } else {
                        sigIndex = nil
                    }
                    let ready = fds.withUnsafeMutableBufferPointer { buf in
                        poll(buf.baseAddress, nfds_t(buf.count), remainingMs)
                    }
                    if ready < 0, errno == EINTR { continue }
                    if let sigIndex, (fds[sigIndex].revents & Int16(POLLIN)) != 0,
                       let sig = sigPipe?.drainSignal() {
                        throw ControlConnectionError.interrupted(sig)
                    }
                    if let stderrIndex, (fds[stderrIndex].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                        drainProxyStderr()
                    }
                    if (fds[0].revents & Int16(POLLERR | POLLHUP)) != 0 {
                        drainProxyStderrBriefly()
                        throw ControlConnectionError.disconnected(formattedDisconnectReason())
                    }
                    continue
                }
                drainProxyStderrBriefly()
                throw ControlConnectionError.disconnected(formattedDisconnectReason())
            }
        }
    }

    private func sendControl(_ message: MuxMessage) throws {
        let frame = try MuxFrameEncoder.control(message)
        try writeAll(frame)
    }

    private func sendPaneInput(paneID: MuxPaneID, bytes: Data) throws {
        let frame = try MuxFrameEncoder.paneBytes(tag: .paneInput, paneID: paneID, bytes: bytes)
        try writeAll(frame)
    }

    private func drainProxyStderr() {
        guard proxyStderrFD >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(proxyStderrFD, &buf, buf.count)
            if n > 0 {
                let remaining = maxStderrBytes - stderrBuffer.count
                if remaining > 0 {
                    stderrBuffer.append(contentsOf: buf.prefix(min(n, remaining)))
                }
                continue
            }
            if n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                _ = Darwin.close(proxyStderrFD)
                proxyStderrFD = -1
                return
            }
            return
        }
    }

    private func drainProxyStderrBriefly() {
        guard proxyStderrFD >= 0 else { return }
        let deadline = cliMonotonicNowNs() &+ 50_000_000
        while proxyStderrFD >= 0 {
            drainProxyStderr()
            guard proxyStderrFD >= 0 else { break }
            let now = cliMonotonicNowNs()
            if now >= deadline { break }
            var pfd = pollfd(fd: proxyStderrFD, events: Int16(POLLIN), revents: 0)
            let waitMs = Int32(max(1, (deadline - now) / 1_000_000))
            if poll(&pfd, 1, waitMs) <= 0 { break }
        }
    }

    private func proxyDiagnosticDetail() -> String {
        let raw = String(decoding: stderrBuffer, as: UTF8.self)
        let lines = raw
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("cterm-net: path ") }
        var detail = lines.joined(separator: "\n")
        if detail.hasPrefix("cterm-net: ") {
            detail = String(detail.dropFirst("cterm-net: ".count))
        }
        return detail
    }

    private func formattedDisconnectReason() -> String {
        let detail = proxyDiagnosticDetail()
        switch resolvedHost {
        case .peer(let host):
            return MuxPeerError.dialFailed(host: host.name, detail: detail).localizedDescription
        case .ssh(let host):
            return detail.isEmpty
                ? "Connection to \(host) closed unexpectedly."
                : "SSH connection to \(host) failed: \(detail)"
        case .local(let ep):
            return detail.isEmpty
                ? "Connection to local cterm-mux (\(ep.path)) closed unexpectedly."
                : "cterm-mux failed: \(detail)"
        }
    }

    /// Reads up to `maxReads` chunks from `sockFD` into `pendingControlMessages` / `pendingStreamFrames`.
    /// Returns `false` if EOF was reached.
    private func readSocketNonBlocking(maxReads: Int = 8) throws -> Bool {
        guard sockFD >= 0 else {
            eofReached = true
            return false
        }
        var buf = [UInt8](repeating: 0, count: 65536)
        var reads = 0
        while reads < maxReads {
            let n = recv(sockFD, &buf, buf.count, 0)
            if n > 0 {
                reads += 1
                let frames = try decoder.append(Data(buf.prefix(n)))
                for frame in frames {
                    if frame.tag == MuxFrameTag.control.rawValue {
                        let msg = try MuxFrameEncoder.decodeControl(frame.payload)
                        pendingControlMessages.append(msg)
                    } else {
                        pendingStreamFrames.append(frame)
                    }
                }
                continue
            }
            if n == 0 {
                eofReached = true
                drainProxyStderrBriefly()
                return false
            }
            if errno == EAGAIN || errno == EWOULDBLOCK {
                return true
            }
            if errno == EINTR { continue }
            eofReached = true
            drainProxyStderrBriefly()
            return false
        }
        return true
    }

    private struct PollEventsResult {
        var signal: Int32?
        var stdinReady: Bool
    }

    private func drainPaneDisplayFrames(
        for paneID: MuxPaneID,
        handler: (Data) throws -> Void
    ) throws {
        var remaining: [MuxFrame] = []
        for frame in pendingStreamFrames {
            if frame.tag == MuxFrameTag.paneDisplayLive.rawValue {
                let (id, _, bytes) = try MuxFrameEncoder.decodePaneBytes(frame.payload)
                if id == paneID {
                    try handler(bytes)
                    continue
                }
            }
            remaining.append(frame)
        }
        pendingStreamFrames = remaining
    }

    private func pollControlEvents(
        watchSocket: Bool,
        watchStdin: Bool = false,
        stdoutQueue: NonBlockingStdoutQueue? = nil,
        socketWriteQueue: NonBlockingSocketWriteQueue? = nil,
        sigPipe: SignalPipe? = nil,
        timeoutMs: Int32
    ) throws -> PollEventsResult {
        var fds: [pollfd] = []
        let sockIndex: Int?
        let wantSocketRead = watchSocket && !eofReached && sockFD >= 0
        let wantSocketWrite = (socketWriteQueue?.pendingBytes ?? 0) > 0 && !(socketWriteQueue?.broken ?? true) && sockFD >= 0
        if wantSocketRead || wantSocketWrite {
            var events: Int16 = 0
            if wantSocketRead { events |= Int16(POLLIN) }
            if wantSocketWrite { events |= Int16(POLLOUT) }
            sockIndex = fds.count
            fds.append(pollfd(fd: sockFD, events: events, revents: 0))
        } else {
            sockIndex = nil
        }
        let stdoutIndex: Int?
        if let stdoutQueue, stdoutQueue.pendingBytes > 0 {
            stdoutIndex = fds.count
            fds.append(pollfd(fd: STDOUT_FILENO, events: Int16(POLLOUT), revents: 0))
        } else {
            stdoutIndex = nil
        }
        let stdinIndex: Int?
        if watchStdin {
            stdinIndex = fds.count
            fds.append(pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0))
        } else {
            stdinIndex = nil
        }
        let stderrIndex: Int?
        if proxyStderrFD >= 0 {
            stderrIndex = fds.count
            fds.append(pollfd(fd: proxyStderrFD, events: Int16(POLLIN), revents: 0))
        } else {
            stderrIndex = nil
        }
        let sigIndex: Int?
        if let sigPipe {
            sigIndex = fds.count
            fds.append(pollfd(fd: sigPipe.readFD, events: Int16(POLLIN), revents: 0))
        } else {
            sigIndex = nil
        }

        let ready = fds.withUnsafeMutableBufferPointer { buf in
            poll(buf.baseAddress, nfds_t(buf.count), timeoutMs)
        }
        if ready < 0 {
            if errno == EINTR { return PollEventsResult(signal: nil, stdinReady: false) }
            throw ControlConnectionError.io(errno)
        }
        if let sigIndex, (fds[sigIndex].revents & Int16(POLLIN)) != 0,
           let sig = sigPipe?.drainSignal() {
            return PollEventsResult(signal: sig, stdinReady: false)
        }
        if let stdoutIndex, (fds[stdoutIndex].revents & Int16(POLLOUT | POLLERR | POLLHUP)) != 0 {
            try stdoutQueue?.flushOnce()
        }
        if let stderrIndex, (fds[stderrIndex].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
            drainProxyStderr()
        }
        if let sockIndex {
            let revents = fds[sockIndex].revents
            if wantSocketWrite, (revents & Int16(POLLOUT | POLLERR | POLLHUP)) != 0 {
                socketWriteQueue?.flushOnce(fd: sockFD)
            }
            if wantSocketRead, (revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                _ = try readSocketNonBlocking()
            }
        }
        let stdinReady = stdinIndex.map {
            (fds[$0].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0
        } ?? false
        return PollEventsResult(signal: nil, stdinReady: stdinReady)
    }

    private func pollForInput(timeoutMs: Int) throws -> Bool {
        if eofReached { return false }
        _ = try pollControlEvents(watchSocket: true, timeoutMs: Int32(clamping: timeoutMs))
        return !eofReached
    }

    private func nextControlMessage(timeoutMs: Int) throws -> MuxMessage {
        let deadline = cliMonotonicNowNs() &+ UInt64(max(1, timeoutMs)) &* 1_000_000
        while true {
            if !pendingControlMessages.isEmpty {
                return pendingControlMessages.removeFirst()
            }
            if eofReached {
                throw ControlConnectionError.disconnected(formattedDisconnectReason())
            }
            let now = cliMonotonicNowNs()
            if now >= deadline {
                drainProxyStderr()
                let detail = proxyDiagnosticDetail()
                if !detail.isEmpty {
                    throw ControlConnectionError.timeout("Timed out waiting for reply from cterm-mux: \(detail)")
                }
                throw ControlConnectionError.timeout("Timed out waiting for reply from cterm-mux.")
            }
            let waitMs = Int(min(UInt64(Int32.max), (deadline - now) / 1_000_000 + 1))
            _ = try pollForInput(timeoutMs: waitMs)
        }
    }

    private func awaitReply(
        requestID: UUID,
        timeoutMs: Int = 30_000,
        deadlineNs explicitDeadlineNs: UInt64? = nil,
        sigPipe: SignalPipe? = nil
    ) throws -> MuxMessage {
        let deadline = explicitDeadlineNs ?? cliDeadlineNs(afterMilliseconds: timeoutMs)
        var deferred: [MuxMessage] = []
        defer {
            if !deferred.isEmpty {
                pendingControlMessages.insert(contentsOf: deferred, at: 0)
            }
        }
        while true {
            if let sig = sigPipe?.drainSignal() {
                throw ControlConnectionError.interrupted(sig)
            }
            while !pendingControlMessages.isEmpty {
                let msg = pendingControlMessages.removeFirst()
                if let msgReqID = Self.replyRequestID(of: msg) {
                    if msgReqID == requestID {
                        if case .controlError(_, let err) = msg {
                            throw ControlConnectionError.serverError(code: err.code, message: err.message)
                        }
                        return msg
                    }
                    deferred.append(msg)
                } else {
                    // Asynchronous stream event (paneExit, controlPromptStart, controlPaneClosed, etc.)
                    deferred.append(msg)
                }
            }
            if eofReached {
                throw ControlConnectionError.disconnected(formattedDisconnectReason())
            }
            let now = cliMonotonicNowNs()
            if now >= deadline {
                throw ControlConnectionError.timeout("Timed out waiting for cterm-mux response.")
            }
            let waitMs = Int32(min(UInt64(Int32.max), (deadline - now) / 1_000_000 + 1))
            let polled = try pollControlEvents(watchSocket: true, sigPipe: sigPipe, timeoutMs: waitMs)
            if let sig = polled.signal {
                throw ControlConnectionError.interrupted(sig)
            }
        }
    }

    private static func replyRequestID(of message: MuxMessage) -> UUID? {
        switch message {
        case .controlListResult(let id, _, _): id
        case .controlCreateResult(let id, _, _, _): id
        case .controlOk(let id, _): id
        case .controlReadScreenResult(let id, _, _, _, _, _, _): id
        case .controlSubscribeResult(let id, _, _, _, _, _, _): id
        case .controlFileTransferReady(let id, _, _, _, _, _, _): id
        case .controlFileUploadResult(let id, _, _): id
        case .controlError(let id, _): id
        default: nil
        }
    }

    // MARK: - Typed RPCs

    func list() throws -> (manifest: MuxWorkspaceManifest, panes: [MuxPaneSummary]) {
        let reqID = UUID()
        try sendControl(.controlList(requestID: reqID))
        let reply = try awaitReply(requestID: reqID)
        guard case .controlListResult(_, let manifest, let panes) = reply else {
            throw ControlConnectionError.protocolError("Unexpected reply to controlList.")
        }
        return (manifest, panes)
    }

    func createTab(
        windowID: MuxWindowID?,
        title: String?,
        launch: MuxPaneLaunch,
        focus: Bool,
        subscribe: Bool,
        ephemeral: Bool
    ) throws -> (windowID: MuxWindowID, tabID: MuxTabID, paneID: MuxPaneID) {
        let reqID = UUID()
        try sendControl(.controlCreateTab(
            requestID: reqID,
            windowID: windowID,
            title: title,
            launch: launch,
            focus: focus,
            subscribe: subscribe,
            ephemeral: ephemeral
        ))
        let reply = try awaitReply(requestID: reqID)
        guard case .controlCreateResult(_, let winID, let tabID, let paneID) = reply else {
            throw ControlConnectionError.protocolError("Unexpected reply to controlCreateTab.")
        }
        return (winID, tabID, paneID)
    }

    func splitPane(
        targetPaneID: MuxPaneID,
        axis: MuxSplitAxis,
        ratio: Double?,
        launch: MuxPaneLaunch,
        focus: Bool,
        subscribe: Bool,
        ephemeral: Bool
    ) throws -> (windowID: MuxWindowID, tabID: MuxTabID, paneID: MuxPaneID) {
        let reqID = UUID()
        try sendControl(.controlSplitPane(
            requestID: reqID,
            targetPaneID: targetPaneID,
            axis: axis,
            ratio: ratio,
            launch: launch,
            focus: focus,
            subscribe: subscribe,
            ephemeral: ephemeral
        ))
        let reply = try awaitReply(requestID: reqID)
        guard case .controlCreateResult(_, let winID, let tabID, let paneID) = reply else {
            throw ControlConnectionError.protocolError("Unexpected reply to controlSplitPane.")
        }
        return (winID, tabID, paneID)
    }

    func focus(paneID: MuxPaneID) throws {
        let reqID = UUID()
        try sendControl(.controlFocus(requestID: reqID, paneID: paneID))
        let reply = try awaitReply(requestID: reqID)
        guard case .controlOk = reply else {
            throw ControlConnectionError.protocolError("Unexpected reply to controlFocus.")
        }
    }

    func renameTab(tabID: MuxTabID, title: String?) throws {
        let reqID = UUID()
        try sendControl(.controlRenameTab(requestID: reqID, tabID: tabID, title: title))
        let reply = try awaitReply(requestID: reqID)
        guard case .controlOk = reply else {
            throw ControlConnectionError.protocolError("Unexpected reply to controlRenameTab.")
        }
    }

    func closePanes(_ paneIDs: [MuxPaneID], timeoutMs: Int = 30_000) throws {
        let reqID = UUID()
        let frame = try MuxFrameEncoder.control(.controlClose(requestID: reqID, paneIDs: paneIDs))
        try writeAll(frame, timeoutMs: min(timeoutMs, 15_000))
        let reply = try awaitReply(requestID: reqID, timeoutMs: timeoutMs)
        guard case .controlOk = reply else {
            throw ControlConnectionError.protocolError("Unexpected reply to controlClose.")
        }
    }

    @discardableResult
    func sendInput(paneID: MuxPaneID, data: Data) throws -> UInt64? {
        let reqID = UUID()
        try sendControl(.controlSend(requestID: reqID, paneID: paneID, data: data))
        let reply = try awaitReply(requestID: reqID)
        guard case .controlOk(_, let outputSeq) = reply else {
            throw ControlConnectionError.protocolError("Unexpected reply to controlSend.")
        }
        return outputSeq
    }

    func readScreen(
        paneID: MuxPaneID,
        format: MuxScreenFormat,
        scrollback: Bool,
        lines: Int?,
        timeoutMs: Int = 30_000
    ) throws -> (data: Data, rows: UInt16, columns: UInt16, scrollbackRows: Int, exitedStatus: Int32?) {
        try readScreenInternal(
            paneID: paneID,
            format: format,
            scrollback: scrollback,
            lines: lines,
            deadlineNs: cliDeadlineNs(afterMilliseconds: timeoutMs),
            sigPipe: nil
        )
    }

    private func readScreenInternal(
        paneID: MuxPaneID,
        format: MuxScreenFormat,
        scrollback: Bool,
        lines: Int?,
        deadlineNs: UInt64,
        sigPipe: SignalPipe?
    ) throws -> (data: Data, rows: UInt16, columns: UInt16, scrollbackRows: Int, exitedStatus: Int32?) {
        let reqID = UUID()
        let frame = try MuxFrameEncoder.control(.controlReadScreen(
            requestID: reqID,
            paneID: paneID,
            format: format,
            scrollback: scrollback,
            lines: lines
        ))
        try writeAll(frame, deadlineNs: deadlineNs, sigPipe: sigPipe)
        let reply = try awaitReply(requestID: reqID, deadlineNs: deadlineNs, sigPipe: sigPipe)
        guard case .controlReadScreenResult(_, _, let data, let rows, let columns, let scrollbackRows, let exited) = reply else {
            throw ControlConnectionError.protocolError("Unexpected reply to controlReadScreen.")
        }
        return (data, rows, columns, scrollbackRows, exited)
    }

    func subscribe(
        paneID: MuxPaneID,
        includeScreen: Bool
    ) throws -> (exitedStatus: Int32?, atPrompt: Bool, lastOutputAgeMs: Int, awaitingOutputAfterInput: Bool, outputSeq: UInt64) {
        let reqID = UUID()
        try sendControl(.controlSubscribe(requestID: reqID, paneID: paneID, includeScreen: includeScreen))
        let reply = try awaitReply(requestID: reqID)
        guard case .controlSubscribeResult(
            _, _, let exitedStatus, let atPrompt, let lastOutputAgeMs, let awaitingOutput, let outputSeq
        ) = reply else {
            throw ControlConnectionError.protocolError("Unexpected reply to controlSubscribe.")
        }
        return (exitedStatus, atPrompt, lastOutputAgeMs, awaitingOutput, outputSeq)
    }

    private func closeEphemeralIgnoringNotFound(_ paneID: MuxPaneID, timeoutMs: Int = 2_000) {
        do {
            try closePanes([paneID], timeoutMs: max(100, timeoutMs))
        } catch ControlConnectionError.serverError(let code, _) where code == "notFound" {
            // Already closed.
        } catch {
            // Drop transport so the daemon retires the ephemeral lease immediately.
            close()
        }
    }

    // MARK: - Streaming & Client-side Wait

    func runOneshot(
        paneID: MuxPaneID,
        mode: OneshotOutputMode,
        timeoutSeconds: Double?,
        keepOpen: Bool,
        streamToStdout: Bool
    ) throws -> OneshotResult {
        let sigPipe = SignalPipe()
        let stdoutQueue = streamToStdout ? NonBlockingStdoutQueue() : nil
        let deadlineNs: UInt64? = timeoutSeconds.map { cliDeadlineNs(afterSeconds: $0) }
        var captured = Data()
        var pendingCR = false
        var exitedStatus: Int32?

        let origStdinFlags = fcntl(STDIN_FILENO, F_GETFL)
        if origStdinFlags >= 0 {
            _ = fcntl(STDIN_FILENO, F_SETFL, origStdinFlags | O_NONBLOCK)
        }
        defer {
            if origStdinFlags >= 0 {
                _ = fcntl(STDIN_FILENO, F_SETFL, origStdinFlags)
            }
        }
        let socketWriteQueue = NonBlockingSocketWriteQueue()
        var stdinEOF = origStdinFlags < 0
        var stdinBuf = [UInt8](repeating: 0, count: 16384)

        func emitChunk(_ chunk: Data) throws {
            guard !chunk.isEmpty, mode != .screen else { return }
            let processed: Data
            if mode == .raw {
                processed = chunk
            } else {
                var out = Data()
                out.reserveCapacity(chunk.count + (pendingCR ? 1 : 0))
                for byte in chunk {
                    if pendingCR {
                        if byte == 0x0A {
                            out.append(0x0A)
                        } else {
                            out.append(0x0D)
                            if byte == 0x0D {
                                continue
                            }
                            out.append(byte)
                        }
                        pendingCR = false
                    } else if byte == 0x0D {
                        pendingCR = true
                    } else {
                        out.append(byte)
                    }
                }
                processed = out
            }
            if !processed.isEmpty {
                if let stdoutQueue {
                    stdoutQueue.append(processed)
                } else {
                    captured.append(processed)
                }
            }
        }

        func flushPendingCR() {
            if pendingCR {
                pendingCR = false
                let cr = Data([0x0D])
                if let stdoutQueue {
                    stdoutQueue.append(cr)
                } else {
                    captured.append(cr)
                }
            }
        }

        while true {
            try drainPaneDisplayFrames(for: paneID, handler: emitChunk)
            if exitedStatus == nil {
                while !pendingControlMessages.isEmpty {
                    let msg = pendingControlMessages.removeFirst()
                    switch msg {
                    case .paneExit(let id, let status, _) where id == paneID:
                        try drainPaneDisplayFrames(for: paneID, handler: emitChunk)
                        flushPendingCR()
                        if mode == .screen {
                            let screenDeadlineNs = deadlineNs ?? cliDeadlineNs(afterSeconds: 30)
                            if cliMonotonicNowNs() >= screenDeadlineNs {
                                if !keepOpen { close() }
                                return OneshotResult(exitCode: 124, output: captured, timedOut: true)
                            }
                            do {
                                let remainingInput = socketWriteQueue.takePending()
                                if !remainingInput.isEmpty {
                                    try writeAll(remainingInput, deadlineNs: screenDeadlineNs, sigPipe: sigPipe)
                                }
                                let screen = try readScreenInternal(
                                    paneID: paneID,
                                    format: .plain,
                                    scrollback: true,
                                    lines: nil,
                                    deadlineNs: screenDeadlineNs,
                                    sigPipe: sigPipe
                                )
                                if let stdoutQueue {
                                    stdoutQueue.append(screen.data)
                                    if let last = screen.data.last, last != 0x0A {
                                        stdoutQueue.append(Data([0x0A]))
                                    }
                                } else {
                                    captured = screen.data
                                }
                            } catch ControlConnectionError.interrupted(let sig) {
                                if !keepOpen { close() }
                                return OneshotResult(exitCode: 128 + sig, output: captured, timedOut: false)
                            } catch ControlConnectionError.timeout {
                                if !keepOpen { close() }
                                return OneshotResult(exitCode: 124, output: captured, timedOut: true)
                            }
                        }
                        exitedStatus = status
                        break
                    case .controlPaneClosed(let id, _) where id == paneID:
                        flushPendingCR()
                        throw ControlConnectionError.captureFailed("Pane was closed before the command exited.")
                    case .error(let err) where err.code == "paneInputBackpressure":
                        FileHandle.standardError.write(Data("cterm: \(err.message)\n".utf8))
                        if !keepOpen { close() }
                        return OneshotResult(exitCode: 1, output: captured, timedOut: false)
                    default:
                        continue
                    }
                    if exitedStatus != nil { break }
                }
            }

            if let stdoutQueue {
                try stdoutQueue.flushOnce()
                if stdoutQueue.brokenPipe {
                    if !keepOpen {
                        // Drop transport immediately so a stalled link never blocks cancellation;
                        // the daemon retires the ephemeral lease on disconnect.
                        close()
                    }
                    return OneshotResult(exitCode: 1, output: captured, timedOut: false)
                }
            }

            if exitedStatus == nil {
                socketWriteQueue.flushOnce(fd: sockFD)
                if socketWriteQueue.broken {
                    if !keepOpen { close() }
                    drainProxyStderrBriefly()
                    throw ControlConnectionError.disconnected(formattedDisconnectReason())
                }
            }

            if let sig = sigPipe?.drainSignal() {
                flushPendingCR()
                if !keepOpen { close() }
                return OneshotResult(exitCode: 128 + sig, output: captured, timedOut: false)
            }

            if let status = exitedStatus, (stdoutQueue?.pendingBytes ?? 0) == 0 {
                if !keepOpen {
                    let closeTimeoutMs: Int
                    if let deadlineNs {
                        let now = cliMonotonicNowNs()
                        closeTimeoutMs = now >= deadlineNs ? 100 : Int(min(UInt64(2_000), (deadlineNs - now) / 1_000_000 + 1))
                    } else {
                        closeTimeoutMs = 2_000
                    }
                    let remainingInput = socketWriteQueue.takePending()
                    if !remainingInput.isEmpty {
                        do {
                            try writeAll(remainingInput, timeoutMs: min(closeTimeoutMs, 2_000))
                        } catch {
                            close()
                            return OneshotResult(exitCode: status, output: captured, timedOut: false)
                        }
                    }
                    closeEphemeralIgnoringNotFound(paneID, timeoutMs: closeTimeoutMs)
                }
                return OneshotResult(exitCode: status, output: captured, timedOut: false)
            }

            if exitedStatus == nil && eofReached {
                flushPendingCR()
                throw ControlConnectionError.captureFailed(formattedDisconnectReason())
            }

            var pollTimeoutMs: Int32 = -1
            if let deadlineNs {
                let now = cliMonotonicNowNs()
                if now >= deadlineNs {
                    flushPendingCR()
                    if !keepOpen {
                        close()
                    }
                    return OneshotResult(exitCode: 124, output: captured, timedOut: true)
                }
                pollTimeoutMs = Int32(min(UInt64(Int32.max), (deadlineNs - now) / 1_000_000 + 1))
            }

            let polled = try pollControlEvents(
                watchSocket: exitedStatus == nil && !(stdoutQueue?.isBackpressured ?? false),
                watchStdin: exitedStatus == nil && !stdinEOF && !socketWriteQueue.isBackpressured,
                stdoutQueue: stdoutQueue,
                socketWriteQueue: exitedStatus == nil ? socketWriteQueue : nil,
                sigPipe: sigPipe,
                timeoutMs: pollTimeoutMs
            )
            if let sig = polled.signal {
                flushPendingCR()
                if !keepOpen {
                    close()
                }
                return OneshotResult(exitCode: 128 + sig, output: captured, timedOut: false)
            }
            if polled.stdinReady && exitedStatus == nil {
                let n = read(STDIN_FILENO, &stdinBuf, stdinBuf.count)
                if n > 0 {
                    let frame = try MuxFrameEncoder.paneBytes(
                        tag: .paneInput,
                        paneID: paneID,
                        bytes: Data(stdinBuf.prefix(n))
                    )
                    socketWriteQueue.append(frame)
                    socketWriteQueue.flushOnce(fd: sockFD)
                } else if n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                    stdinEOF = true
                }
            }
        }
    }

    func runLink(paneID: MuxPaneID, closeOnEOF: Bool) throws -> Int32 {
        let sigPipe = SignalPipe()
        let stdoutQueue = NonBlockingStdoutQueue()
        let isTTY = isatty(STDIN_FILENO) != 0
        var savedTermios = termios()
        var enteredRawMode = false
        if isTTY, tcgetattr(STDIN_FILENO, &savedTermios) == 0 {
            var raw = savedTermios
            cfmakeraw(&raw)
            if tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 {
                enteredRawMode = true
            }
        }
        defer {
            if enteredRawMode {
                _ = tcsetattr(STDIN_FILENO, TCSANOW, &savedTermios)
            }
        }

        let origStdinFlags = fcntl(STDIN_FILENO, F_GETFL)
        if origStdinFlags >= 0 {
            _ = fcntl(STDIN_FILENO, F_SETFL, origStdinFlags | O_NONBLOCK)
        }
        defer {
            if origStdinFlags >= 0 {
                _ = fcntl(STDIN_FILENO, F_SETFL, origStdinFlags)
            }
        }

        let socketWriteQueue = NonBlockingSocketWriteQueue()
        var stdinEOF = false
        var sentLinkedInput = false
        var pendingCloseRequestID: UUID?
        var finalExitStatus: Int32?
        var stdinBuf = [UInt8](repeating: 0, count: 16384)

        while true {
            try drainPaneDisplayFrames(for: paneID) { stdoutQueue.append($0) }
            if finalExitStatus == nil {
                while !pendingControlMessages.isEmpty {
                    let msg = pendingControlMessages.removeFirst()
                    switch msg {
                    case .paneExit(let id, let status, _) where id == paneID:
                        try drainPaneDisplayFrames(for: paneID) { stdoutQueue.append($0) }
                        finalExitStatus = status
                        break
                    case .controlPaneClosed(let id, let status) where id == paneID:
                        try drainPaneDisplayFrames(for: paneID) { stdoutQueue.append($0) }
                        finalExitStatus = status ?? 0
                        break
                    case .controlOk(let reqID, _) where reqID == pendingCloseRequestID:
                        pendingCloseRequestID = nil
                        try drainPaneDisplayFrames(for: paneID) { stdoutQueue.append($0) }
                        finalExitStatus = 0
                        break
                    case .controlError(let reqID, let err) where reqID == pendingCloseRequestID:
                        pendingCloseRequestID = nil
                        if err.code == "notFound" {
                            finalExitStatus = 0
                        } else {
                            FileHandle.standardError.write(Data("cterm: \(err.message)\n".utf8))
                            return 1
                        }
                        break
                    case .error(let err) where err.code == "paneInputBackpressure":
                        FileHandle.standardError.write(Data("cterm: \(err.message)\n".utf8))
                        return 1
                    default:
                        continue
                    }
                    if finalExitStatus != nil { break }
                }
            }

            try stdoutQueue.flushOnce()
            if stdoutQueue.brokenPipe {
                return 1
            }
            socketWriteQueue.flushOnce(fd: sockFD)
            if socketWriteQueue.broken {
                drainProxyStderrBriefly()
                throw ControlConnectionError.disconnected(formattedDisconnectReason())
            }
            if let status = finalExitStatus, stdoutQueue.pendingBytes == 0 {
                return status
            }

            if finalExitStatus == nil && eofReached {
                throw ControlConnectionError.disconnected(formattedDisconnectReason())
            }

            let polled = try pollControlEvents(
                watchSocket: finalExitStatus == nil && !stdoutQueue.isBackpressured,
                watchStdin: finalExitStatus == nil && !stdinEOF && !socketWriteQueue.isBackpressured,
                stdoutQueue: stdoutQueue,
                socketWriteQueue: socketWriteQueue,
                sigPipe: sigPipe,
                timeoutMs: -1
            )
            if let sig = polled.signal {
                return 128 + sig
            }
            if polled.stdinReady {
                let n = read(STDIN_FILENO, &stdinBuf, stdinBuf.count)
                if n > 0 {
                    let chunk = Data(stdinBuf.prefix(n))
                    if isTTY, let detachIdx = chunk.firstIndex(of: 0x1D) {
                        let prefix = chunk.prefix(upTo: detachIdx)
                        if !prefix.isEmpty {
                            sentLinkedInput = true
                            let frame = try MuxFrameEncoder.paneBytes(
                                tag: .paneInput,
                                paneID: paneID,
                                bytes: Data(prefix)
                            )
                            socketWriteQueue.append(frame)
                        }
                        // Send an ordered zero-byte controlSend barrier behind all prior paneInput
                        // frames and wait for cterm-mux to acknowledge it (while watching for any
                        // preceding paneInputBackpressure/paneClosed error) so input buffered in a
                        // local or remote proxy is never silently dropped on detach.
                        let syncReqID = UUID()
                        let syncFrame = try MuxFrameEncoder.control(
                            .controlSend(requestID: syncReqID, paneID: paneID, data: Data())
                        )
                        socketWriteQueue.append(syncFrame)
                        socketWriteQueue.flushOnce(fd: sockFD)

                        let syncDeadlineNs = cliDeadlineNs(afterSeconds: 2.0)
                        while true {
                            try drainPaneDisplayFrames(for: paneID) { _ in }
                            while !pendingControlMessages.isEmpty {
                                let msg = pendingControlMessages.removeFirst()
                                switch msg {
                                case .error(let err)
                                where err.code == "paneInputBackpressure" || err.code == "paneClosed":
                                    FileHandle.standardError.write(Data("cterm: \(err.message)\n".utf8))
                                    return 1
                                case .controlOk(let reqID, _) where reqID == syncReqID:
                                    return 0
                                case .controlError(let reqID, let err) where reqID == syncReqID:
                                    if !sentLinkedInput && (err.code == "paneExited" || err.code == "notFound") {
                                        return 0
                                    }
                                    FileHandle.standardError.write(Data("cterm: \(err.message)\n".utf8))
                                    return 1
                                default:
                                    continue
                                }
                            }
                            if socketWriteQueue.broken || eofReached {
                                FileHandle.standardError.write(
                                    Data("cterm: detached before queued input could be delivered to cterm-mux\n".utf8)
                                )
                                return 1
                            }
                            let now = cliMonotonicNowNs()
                            if now >= syncDeadlineNs {
                                FileHandle.standardError.write(
                                    Data("cterm: detached before queued input could be delivered to cterm-mux\n".utf8)
                                )
                                return 1
                            }
                            let waitMs = Int32(min(UInt64(Int32.max), (syncDeadlineNs - now) / 1_000_000 + 1))
                            let drainPolled = try pollControlEvents(
                                watchSocket: true,
                                watchStdin: false,
                                stdoutQueue: stdoutQueue,
                                socketWriteQueue: socketWriteQueue,
                                sigPipe: sigPipe,
                                timeoutMs: waitMs
                            )
                            if let sig = drainPolled.signal {
                                return 128 + sig
                            }
                            socketWriteQueue.flushOnce(fd: sockFD)
                        }
                    }
                    if !chunk.isEmpty {
                        sentLinkedInput = true
                        let frame = try MuxFrameEncoder.paneBytes(
                            tag: .paneInput,
                            paneID: paneID,
                            bytes: chunk
                        )
                        socketWriteQueue.append(frame)
                        socketWriteQueue.flushOnce(fd: sockFD)
                    }
                } else if n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                    stdinEOF = true
                    if closeOnEOF {
                        let reqID = UUID()
                        pendingCloseRequestID = reqID
                        let frame = try MuxFrameEncoder.control(.controlClose(requestID: reqID, paneIDs: [paneID]))
                        socketWriteQueue.append(frame)
                        socketWriteQueue.flushOnce(fd: sockFD)
                    }
                }
            }
        }
    }

    func waitForCondition(
        paneID: MuxPaneID,
        condition: WaitCondition,
        sinceSeq: UInt64? = nil,
        timeoutSeconds: Double?
    ) throws -> WaitOutcome {
        let sub = try subscribe(paneID: paneID, includeScreen: false)
        var waitingForOutputAfterInput = sub.awaitingOutputAfterInput
        switch condition {
        case .exit:
            if let status = sub.exitedStatus {
                return WaitOutcome(exitCode: 0, reason: "exit", paneExitStatus: status)
            }
        case .prompt:
            if sub.atPrompt {
                return WaitOutcome(exitCode: 0, reason: "prompt", paneExitStatus: nil)
            }
            if let status = sub.exitedStatus {
                return WaitOutcome(exitCode: 1, reason: "exited", paneExitStatus: status)
            }
        case .output:
            if let sinceSeq, sub.outputSeq > sinceSeq {
                return WaitOutcome(exitCode: 0, reason: "output", paneExitStatus: nil)
            }
            if let status = sub.exitedStatus {
                return WaitOutcome(exitCode: 1, reason: "exited", paneExitStatus: status)
            }
        case .idle(let ms):
            if let status = sub.exitedStatus {
                return WaitOutcome(exitCode: 0, reason: "exit", paneExitStatus: status)
            }
            if !waitingForOutputAfterInput && sub.lastOutputAgeMs >= ms {
                return WaitOutcome(exitCode: 0, reason: "idle", paneExitStatus: nil)
            }
        }

        let overallDeadlineNs: UInt64? = timeoutSeconds.map { cliDeadlineNs(afterSeconds: $0) }
        var idleDeadlineNs: UInt64?
        if case .idle(let ms) = condition, !waitingForOutputAfterInput {
            let remainingMs = max(1, ms - sub.lastOutputAgeMs)
            idleDeadlineNs = cliDeadlineNs(afterMilliseconds: remainingMs)
        }

        var observedSeq = sub.outputSeq

        while true {
            // Drain raw PTY display frames so the receive buffer stays bounded, but drive
            // sequence and idle transitions strictly from daemon-authored `.controlOutput`
            // notifications so kernel echo from other clients never advances `observedSeq`.
            try drainPaneDisplayFrames(for: paneID) { _ in }

            while !pendingControlMessages.isEmpty {
                let msg = pendingControlMessages.removeFirst()
                switch msg {
                case .controlOutput(let id, let outputSeq) where id == paneID:
                    waitingForOutputAfterInput = false
                    if outputSeq > observedSeq { observedSeq = outputSeq }
                    switch condition {
                    case .output:
                        if sinceSeq == nil || observedSeq > sinceSeq! {
                            return WaitOutcome(exitCode: 0, reason: "output", paneExitStatus: nil)
                        }
                    case .idle(let ms):
                        idleDeadlineNs = cliDeadlineNs(afterMilliseconds: ms)
                    case .exit, .prompt:
                        break
                    }
                case .paneExit(let id, let status, _) where id == paneID:
                    switch condition {
                    case .exit, .idle:
                        return WaitOutcome(exitCode: 0, reason: "exit", paneExitStatus: status)
                    case .prompt, .output:
                        return WaitOutcome(exitCode: 1, reason: "exited", paneExitStatus: status)
                    }
                case .controlPromptStart(let id) where id == paneID:
                    if case .prompt = condition {
                        return WaitOutcome(exitCode: 0, reason: "prompt", paneExitStatus: nil)
                    }
                case .controlPaneClosed(let id, let status) where id == paneID:
                    return WaitOutcome(exitCode: 1, reason: "closed", paneExitStatus: status)
                default:
                    continue
                }
            }

            if eofReached {
                return WaitOutcome(exitCode: 1, reason: "disconnected", paneExitStatus: nil)
            }

            let now = cliMonotonicNowNs()
            if let overallDeadlineNs, now >= overallDeadlineNs {
                return WaitOutcome(exitCode: 124, reason: "timeout", paneExitStatus: nil)
            }
            if let idleDeadlineNs, now >= idleDeadlineNs {
                return WaitOutcome(exitCode: 0, reason: "idle", paneExitStatus: nil)
            }

            let nextDeadline: UInt64?
            switch (overallDeadlineNs, idleDeadlineNs) {
            case (let a?, let b?): nextDeadline = min(a, b)
            case (let a?, nil): nextDeadline = a
            case (nil, let b?): nextDeadline = b
            case (nil, nil): nextDeadline = nil
            }
            let waitMs: Int
            if let nextDeadline {
                waitMs = Int(min(UInt64(Int32.max), (nextDeadline > now ? (nextDeadline - now) : 0) / 1_000_000 + 1))
            } else {
                waitMs = -1
            }
            _ = try pollForInput(timeoutMs: waitMs)
        }
    }

    // MARK: - File Transfers

    private func requireFileTransferCapability() throws {
        guard serverCapabilities.contains(MuxCapability.fileTransfer) else {
            let versionDesc = serverBuild ?? "an older cterm-mux"
            switch resolvedHost {
            case .peer(let host):
                throw ControlConnectionError.daemonUnsupported(
                    "\(host.name) is running \(versionDesc), which does not support file transfers. Update and restart cterm-mux on \(host.name) itself."
                )
            case .ssh(let host):
                throw ControlConnectionError.daemonUnsupported(
                    "\(host) is running \(versionDesc), which does not support file transfers. Restart the server on \(host) (File > Restart Server or 'cterm-mux stop')."
                )
            case .local:
                throw ControlConnectionError.daemonUnsupported(
                    "Local cterm-mux is running \(versionDesc), which does not support file transfers. Restart it via File > Restart Server or 'cterm-mux stop'."
                )
            }
        }
    }

    private static func writeAllLocalFile(_ fd: Int32, _ data: Data) throws {
        guard !data.isEmpty else { return }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if n > 0 {
                    offset += n
                    continue
                }
                if n < 0, errno == EINTR { continue }
                throw ControlConnectionError.io(errno != 0 ? errno : EIO)
            }
        }
    }

    func uploadFile(
        localPath rawLocalPath: String,
        remotePath: String,
        overwrite: Bool = true,
        timeoutSeconds: Double? = nil
    ) throws -> FileTransferResult {
        try requireFileTransferCapability()

        guard !rawLocalPath.isEmpty, !rawLocalPath.utf8.contains(0) else {
            throw ControlConnectionError.protocolError("Invalid local path.")
        }
        let expandedLocal = (rawLocalPath as NSString).expandingTildeInPath
        let fd = Darwin.open(expandedLocal, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            throw ControlConnectionError.protocolError(
                "Cannot open local file '\(rawLocalPath)': \(String(cString: strerror(errno)))"
            )
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw ControlConnectionError.io(errno)
        }
        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFDIR {
            throw ControlConnectionError.protocolError("Local path is a directory: \(rawLocalPath)")
        }
        guard fileType == S_IFREG else {
            throw ControlConnectionError.protocolError("Local path is not a regular file: \(rawLocalPath)")
        }

        let size = UInt64(max(0, st.st_size))
        let mode = UInt16(st.st_mode & 0o777)
        let sourceName = (expandedLocal as NSString).lastPathComponent
        let transferID = UUID()
        let beginReqID = UUID()
        let overallDeadlineNs = timeoutSeconds.map { cliDeadlineNs(afterSeconds: $0) }
        let sigPipe = SignalPipe()

        func remainingDeadline(defaultMs: Int = 30_000) throws -> UInt64 {
            let now = cliMonotonicNowNs()
            if let overallDeadlineNs {
                if now >= overallDeadlineNs {
                    throw ControlConnectionError.timeout("File upload timed out.")
                }
                return overallDeadlineNs
            }
            return cliDeadlineNs(afterMilliseconds: defaultMs)
        }

        let beginFrame = try MuxFrameEncoder.control(.controlFileUploadBegin(
            requestID: beginReqID,
            transferID: transferID,
            path: remotePath,
            sourceName: sourceName,
            size: size,
            mode: mode,
            overwrite: overwrite
        ))
        try writeAll(beginFrame, deadlineNs: try remainingDeadline(), sigPipe: sigPipe)
        let readyMsg = try awaitReply(
            requestID: beginReqID,
            deadlineNs: try remainingDeadline(),
            sigPipe: sigPipe
        )
        guard case .controlFileTransferReady(
            _,
            let readyTransferID,
            let resolvedRemotePath,
            _,
            _,
            let serverChunkSize,
            let serverWindowBytes
        ) = readyMsg, readyTransferID == transferID else {
            throw ControlConnectionError.protocolError("Unexpected reply to controlFileUploadBegin.")
        }

        let chunkSize = max(1, min(serverChunkSize, MuxLimits.fileChunkBytes))
        let windowBytes = UInt64(max(chunkSize, serverWindowBytes))
        let writeQueue = NonBlockingSocketWriteQueue()
        var readBuffer = [UInt8](repeating: 0, count: chunkSize)
        var sentBytes: UInt64 = 0
        var ackedBytes: UInt64 = 0
        var transferActive = true
        let stallTimeoutNs: UInt64 = 60_000_000_000
        var lastProgressNs = cliMonotonicNowNs()

        defer {
            if transferActive,
               writeQueue.pendingBytes == 0,
               !writeQueue.broken,
               !eofReached {
                if let cancelFrame = try? MuxFrameEncoder.control(.controlFileTransferCancel(transferID: transferID)) {
                    try? writeAll(cancelFrame, timeoutMs: 1_000)
                }
            }
        }

        while ackedBytes < size || sentBytes < size || writeQueue.pendingBytes > 0 {
            if let sig = sigPipe?.drainSignal() {
                throw ControlConnectionError.interrupted(sig)
            }

            var madeProgress = false
            var deferred: [MuxMessage] = []
            while !pendingControlMessages.isEmpty {
                let msg = pendingControlMessages.removeFirst()
                switch msg {
                case .controlFileChunkAck(let id, let received) where id == transferID:
                    guard received <= sentBytes else {
                        throw ControlConnectionError.protocolError(
                            "Server acknowledged \(received) bytes, exceeding \(sentBytes) bytes sent."
                        )
                    }
                    if received > ackedBytes {
                        ackedBytes = received
                        madeProgress = true
                    }
                case .controlFileTransferFailed(let id, let err) where id == transferID:
                    transferActive = false
                    throw ControlConnectionError.serverError(code: err.code, message: err.message)
                default:
                    deferred.append(msg)
                }
            }
            if !deferred.isEmpty {
                pendingControlMessages.insert(contentsOf: deferred, at: 0)
            }

            if sentBytes < size,
               writeQueue.pendingBytes == 0,
               sentBytes - ackedBytes < windowBytes {
                let remaining = size - sentBytes
                let toRead = Int(min(UInt64(chunkSize), remaining))
                var bytesRead = 0
                while true {
                    let n = Darwin.read(fd, &readBuffer, toRead)
                    if n >= 0 {
                        bytesRead = n
                        break
                    }
                    if errno == EINTR { continue }
                    throw ControlConnectionError.io(errno)
                }
                guard bytesRead > 0 else {
                    throw ControlConnectionError.protocolError(
                        "Unexpected EOF reading local file '\(rawLocalPath)' (file may have been modified during upload)."
                    )
                }
                let frame = try MuxFrameEncoder.fileChunk(
                    transferID: transferID,
                    offset: sentBytes,
                    bytes: Data(readBuffer.prefix(bytesRead))
                )
                writeQueue.append(frame)
                writeQueue.flushOnce(fd: sockFD)
                sentBytes += UInt64(bytesRead)
                lastProgressNs = cliMonotonicNowNs()
                continue
            }

            if madeProgress {
                lastProgressNs = cliMonotonicNowNs()
                continue
            }

            if writeQueue.broken || eofReached {
                throw ControlConnectionError.disconnected(formattedDisconnectReason())
            }

            let now = cliMonotonicNowNs()
            let stepDeadline = overallDeadlineNs ?? (lastProgressNs &+ stallTimeoutNs)
            if now >= stepDeadline {
                throw ControlConnectionError.timeout("File upload timed out.")
            }
            let prevPending = writeQueue.pendingBytes
            let waitMs = Int32(min(UInt64(Int32.max), (stepDeadline - now) / 1_000_000 + 1))
            let polled = try pollControlEvents(
                watchSocket: true,
                socketWriteQueue: writeQueue,
                sigPipe: sigPipe,
                timeoutMs: waitMs
            )
            if let sig = polled.signal {
                throw ControlConnectionError.interrupted(sig)
            }
            if writeQueue.pendingBytes < prevPending {
                lastProgressNs = cliMonotonicNowNs()
            }
        }

        let finishReqID = UUID()
        let finishFrame = try MuxFrameEncoder.control(.controlFileUploadFinish(
            requestID: finishReqID,
            transferID: transferID
        ))
        try writeAll(finishFrame, deadlineNs: try remainingDeadline(), sigPipe: sigPipe)
        let finishReply = try awaitReply(
            requestID: finishReqID,
            deadlineNs: try remainingDeadline(),
            sigPipe: sigPipe
        )
        transferActive = false
        guard case .controlFileUploadResult(_, let finalRemotePath, let bytesWritten) = finishReply else {
            throw ControlConnectionError.protocolError("Unexpected reply to controlFileUploadFinish.")
        }
        return FileTransferResult(
            localPath: expandedLocal,
            remotePath: finalRemotePath.isEmpty ? resolvedRemotePath : finalRemotePath,
            bytes: bytesWritten
        )
    }

    func downloadFile(
        remotePath: String,
        localPath rawLocalPath: String?,
        overwrite: Bool = true,
        timeoutSeconds: Double? = nil
    ) throws -> FileTransferResult {
        try requireFileTransferCapability()

        if let rawLocalPath {
            guard !rawLocalPath.isEmpty, !rawLocalPath.utf8.contains(0) else {
                throw ControlConnectionError.protocolError("Invalid local path.")
            }
            let expanded = (rawLocalPath as NSString).expandingTildeInPath
            var preStat = stat()
            let isDirTarget = rawLocalPath.hasSuffix("/")
                || (stat(expanded, &preStat) == 0 && (preStat.st_mode & S_IFMT) == S_IFDIR)
            if !isDirTarget && !overwrite {
                var existing = stat()
                if lstat(expanded, &existing) == 0 {
                    throw ControlConnectionError.protocolError("Local file already exists: \(expanded)")
                }
            }
        }

        let transferID = UUID()
        let beginReqID = UUID()
        let overallDeadlineNs = timeoutSeconds.map { cliDeadlineNs(afterSeconds: $0) }
        let sigPipe = SignalPipe()

        func remainingDeadline(defaultMs: Int = 60_000) throws -> UInt64 {
            let now = cliMonotonicNowNs()
            if let overallDeadlineNs {
                if now >= overallDeadlineNs {
                    throw ControlConnectionError.timeout("File download timed out.")
                }
                return overallDeadlineNs
            }
            return cliDeadlineNs(afterMilliseconds: defaultMs)
        }

        let beginFrame = try MuxFrameEncoder.control(.controlFileDownloadBegin(
            requestID: beginReqID,
            transferID: transferID,
            path: remotePath
        ))
        try writeAll(beginFrame, deadlineNs: try remainingDeadline(defaultMs: 30_000), sigPipe: sigPipe)
        let readyMsg = try awaitReply(
            requestID: beginReqID,
            deadlineNs: try remainingDeadline(defaultMs: 30_000),
            sigPipe: sigPipe
        )
        guard case .controlFileTransferReady(
            _,
            let readyTransferID,
            let resolvedRemotePath,
            let expectedSize,
            let remoteMode,
            _,
            _
        ) = readyMsg, readyTransferID == transferID else {
            throw ControlConnectionError.protocolError("Unexpected reply to controlFileDownloadBegin.")
        }

        var transferActive = true
        defer {
            if transferActive {
                if let cancelFrame = try? MuxFrameEncoder.control(.controlFileTransferCancel(transferID: transferID)) {
                    try? writeAll(cancelFrame, timeoutMs: 1_000)
                }
            }
        }

        let remoteBasename = (resolvedRemotePath as NSString).lastPathComponent
        let destPath: String
        if let rawLocalPath {
            var expanded = (rawLocalPath as NSString).expandingTildeInPath
            while expanded.count > 1 && expanded.hasSuffix("/") {
                expanded.removeLast()
            }
            var st = stat()
            if rawLocalPath.hasSuffix("/") || (stat(expanded, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR) {
                destPath = (expanded as NSString).appendingPathComponent(remoteBasename)
            } else {
                destPath = expanded
            }
        } else {
            destPath = (FileManager.default.currentDirectoryPath as NSString)
                .appendingPathComponent(remoteBasename)
        }

        var destStat = stat()
        if stat(destPath, &destStat) == 0, (destStat.st_mode & S_IFMT) == S_IFDIR {
            throw ControlConnectionError.protocolError("Local destination is a directory: \(destPath)")
        }
        if !overwrite {
            var existing = stat()
            if lstat(destPath, &existing) == 0 {
                throw ControlConnectionError.protocolError("Local file already exists: \(destPath)")
            }
        }

        let rawParent = (destPath as NSString).deletingLastPathComponent
        let parentDir = rawParent.isEmpty ? "." : rawParent
        let tempPath = (parentDir as NSString).appendingPathComponent(".cterm-download-\(transferID.uuidString).tmp")
        var tempFD = Darwin.open(tempPath, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, mode_t(0o600))
        guard tempFD >= 0 else {
            throw ControlConnectionError.protocolError(
                "Cannot create local file '\(destPath)': \(String(cString: strerror(errno)))"
            )
        }
        var keepTemp = false
        defer {
            if tempFD >= 0 {
                _ = Darwin.close(tempFD)
                tempFD = -1
            }
            if !keepTemp {
                _ = Darwin.unlink(tempPath)
            }
        }

        var receivedBytes: UInt64 = 0
        var completed = false
        let stallTimeoutNs: UInt64 = 60_000_000_000
        var lastProgressNs = cliMonotonicNowNs()

        while !completed {
            if let sig = sigPipe?.drainSignal() {
                throw ControlConnectionError.interrupted(sig)
            }

            if !pendingStreamFrames.isEmpty {
                var remainingFrames: [MuxFrame] = []
                for frame in pendingStreamFrames {
                    if frame.tag == MuxFrameTag.fileChunk.rawValue {
                        let (id, offset, bytes) = try MuxFrameEncoder.decodeFileChunk(frame.payload)
                        if id == transferID {
                            guard offset == receivedBytes,
                                  UInt64(bytes.count) <= expectedSize - receivedBytes else {
                                throw ControlConnectionError.protocolError(
                                    "Out-of-order or oversized file chunk (offset \(offset), expected \(receivedBytes))."
                                )
                            }
                            try Self.writeAllLocalFile(tempFD, bytes)
                            receivedBytes += UInt64(bytes.count)
                            lastProgressNs = cliMonotonicNowNs()
                            let ackFrame = try MuxFrameEncoder.control(.controlFileChunkAck(
                                transferID: transferID,
                                receivedBytes: receivedBytes
                            ))
                            try writeAll(ackFrame, deadlineNs: try remainingDeadline(), sigPipe: sigPipe)
                        }
                        // Never retain mismatched fileChunk frames unboundedly.
                        continue
                    }
                    remainingFrames.append(frame)
                }
                pendingStreamFrames = remainingFrames
            }

            var deferred: [MuxMessage] = []
            while !pendingControlMessages.isEmpty {
                let msg = pendingControlMessages.removeFirst()
                switch msg {
                case .controlFileDownloadComplete(let id, let bytesSent) where id == transferID:
                    transferActive = false
                    guard receivedBytes == bytesSent, receivedBytes == expectedSize else {
                        throw ControlConnectionError.protocolError(
                            "Download incomplete: expected \(expectedSize) bytes, received \(receivedBytes)."
                        )
                    }
                    completed = true
                case .controlFileTransferFailed(let id, let err) where id == transferID:
                    transferActive = false
                    throw ControlConnectionError.serverError(code: err.code, message: err.message)
                default:
                    deferred.append(msg)
                }
            }
            if !deferred.isEmpty {
                pendingControlMessages.insert(contentsOf: deferred, at: 0)
            }

            if completed { break }
            if eofReached {
                throw ControlConnectionError.disconnected(formattedDisconnectReason())
            }

            let now = cliMonotonicNowNs()
            let stepDeadline = overallDeadlineNs ?? (lastProgressNs &+ stallTimeoutNs)
            if now >= stepDeadline {
                throw ControlConnectionError.timeout("File download timed out.")
            }
            let waitMs = Int32(min(UInt64(Int32.max), (stepDeadline - now) / 1_000_000 + 1))
            let polled = try pollControlEvents(watchSocket: true, sigPipe: sigPipe, timeoutMs: waitMs)
            if let sig = polled.signal {
                throw ControlConnectionError.interrupted(sig)
            }
        }

        if let remoteMode {
            _ = fchmod(tempFD, mode_t(remoteMode & 0o777))
        }
        let closeFD = tempFD
        tempFD = -1
        if Darwin.close(closeFD) != 0 {
            throw ControlConnectionError.io(errno)
        }

        if overwrite {
            if Darwin.rename(tempPath, destPath) != 0 {
                throw ControlConnectionError.io(errno)
            }
        } else {
            if Darwin.link(tempPath, destPath) == 0 {
                _ = Darwin.unlink(tempPath)
            } else {
                let err = errno
                if err == EEXIST {
                    throw ControlConnectionError.protocolError("Local file already exists: \(destPath)")
                }
                if err == EXDEV || err == EPERM || err == ENOTSUP || err == ENOSYS || err == EOPNOTSUPP {
                    if renamex_np(tempPath, destPath, UInt32(RENAME_EXCL)) != 0 {
                        let renameErr = errno
                        if renameErr == EEXIST {
                            throw ControlConnectionError.protocolError("Local file already exists: \(destPath)")
                        }
                        throw ControlConnectionError.io(renameErr)
                    }
                } else {
                    throw ControlConnectionError.io(err)
                }
            }
        }
        keepTemp = true

        return FileTransferResult(
            localPath: destPath,
            remotePath: resolvedRemotePath,
            bytes: receivedBytes
        )
    }
}
