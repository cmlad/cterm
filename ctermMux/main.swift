#if canImport(Darwin)
import Darwin
import MachO
#elseif canImport(Musl)
import CMuxProcess
import Musl
#else
import CMuxProcess
import Glibc
#endif
import Foundation

private enum MuxCommand {
    case version
    case serve(endpoint: MuxEndpoint, autoStarted: Bool)
    case hold(socketPath: String)
    case proxy(endpoint: MuxEndpoint)
    case stop(endpoint: MuxEndpoint)

    init(arguments: [String], environment: [String: String]) throws {
        guard arguments.count >= 2 else {
            throw MuxProtocolError.invalidEndpoint(
                "usage: cterm-mux <serve|hold|proxy|stop|version> [--socket PATH] [--auto-started]"
            )
        }
        let subcommand = arguments[1]
        if subcommand == "version" || subcommand == "--version" {
            self = .version
            return
        }
        if subcommand == "hold" {
            var socketPath: String?
            var index = 2
            while index < arguments.count {
                switch arguments[index] {
                case "--socket":
                    guard index + 1 < arguments.count else {
                        throw MuxProtocolError.invalidEndpoint("--socket requires a path")
                    }
                    socketPath = arguments[index + 1]
                    index += 2
                default:
                    throw MuxProtocolError.invalidEndpoint("unknown argument: \(arguments[index])")
                }
            }
            guard let socketPath else {
                throw MuxProtocolError.invalidEndpoint("cterm-mux hold requires --socket PATH")
            }
            try MuxEndpoint.validateSocketPath(socketPath)
            self = .hold(socketPath: socketPath)
            return
        }
        guard ["serve", "proxy", "stop"].contains(subcommand) else {
            throw MuxProtocolError.invalidEndpoint(
                "usage: cterm-mux <serve|hold|proxy|stop|version> [--socket PATH] [--auto-started]"
            )
        }
        var endpointArguments = [arguments[0]]
        var autoStarted = false
        var index = 2
        while index < arguments.count {
            switch arguments[index] {
            case "--socket":
                guard index + 1 < arguments.count else {
                    throw MuxProtocolError.invalidEndpoint("--socket requires a path")
                }
                endpointArguments.append("--mux-socket")
                endpointArguments.append(arguments[index + 1])
                index += 2
            case "--auto-started":
                autoStarted = true
                index += 1
            default:
                throw MuxProtocolError.invalidEndpoint("unknown argument: \(arguments[index])")
            }
        }
        let endpoint = try MuxEndpoint.resolve(arguments: endpointArguments, environment: environment)
        switch subcommand {
        case "serve": self = .serve(endpoint: endpoint, autoStarted: autoStarted)
        case "stop": self = .stop(endpoint: endpoint)
        default: self = .proxy(endpoint: endpoint)
        }
    }
}

private func connectUnixSocket(path: String) -> (fd: Int32, err: Int32) {
    #if canImport(Darwin) || canImport(Musl)
    let sockType: Int32 = SOCK_STREAM
    #else
    let sockType: Int32 = Int32(SOCK_STREAM.rawValue)
    #endif
    let fd = socket(AF_UNIX, sockType, 0)
    guard fd >= 0 else { return (-1, errno) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8CString)
    guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
        close(fd)
        return (-1, ENAMETOOLONG)
    }
    withUnsafeMutablePointer(to: &address.sun_path) { pointer in
        pointer.withMemoryRebound(to: CChar.self, capacity: bytes.count) { destination in
            for (index, byte) in bytes.enumerated() { destination[index] = byte }
        }
    }
    let pathOffset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path) ?? MemoryLayout<sa_family_t>.size
    let length = socklen_t(pathOffset + bytes.count)
    let rc = withUnsafePointer(to: address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, length)
        }
    }
    if rc == 0 { return (fd, 0) }
    let err = errno
    close(fd)
    return (-1, err)
}

private func resolvedExecutablePath() -> String {
    #if canImport(Darwin)
    var size: UInt32 = 4096
    var rawPath = [CChar](repeating: 0, count: Int(size))
    if _NSGetExecutablePath(&rawPath, &size) != 0 {
        rawPath = [CChar](repeating: 0, count: Int(size))
        _ = _NSGetExecutablePath(&rawPath, &size)
    }
    let resolved = rawPath.withUnsafeBufferPointer { buf -> String? in
        guard let base = buf.baseAddress else { return nil }
        if let real = realpath(base, nil) {
            defer { free(real) }
            return String(cString: real)
        }
        return String(cString: base)
    }
    if let resolved, !resolved.isEmpty { return resolved }
    #elseif os(Linux)
    var buffer = [CChar](repeating: 0, count: 4096)
    let count = readlink("/proc/self/exe", &buffer, buffer.count - 1)
    if count > 0 {
        var path = String(decoding: buffer.prefix(Int(count)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        if path.hasSuffix(" (deleted)") {
            path.removeLast(" (deleted)".count)
        }
        return path
    }
    #endif
    let arg0 = CommandLine.arguments.first ?? "cterm-mux"
    if arg0.hasPrefix("/") { return arg0 }
    return (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(arg0)
}

private func spawnBackgroundDaemon(endpoint: MuxEndpoint) throws {
    let exe = resolvedExecutablePath()
    #if os(Linux)
    if let runtimeDir = ProcessInfo.processInfo.environment["XDG_RUNTIME_DIR"],
       FileManager.default.fileExists(atPath: (runtimeDir as NSString).appendingPathComponent("systemd/private")),
       FileManager.default.isExecutableFile(atPath: "/usr/bin/systemd-run") {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/systemd-run")
        var args = ["--user", "--scope", "--quiet", "--", exe, "serve", "--auto-started"]
        if !endpoint.isDefault { args += ["--socket", endpoint.path] }
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        if (try? process.run()) != nil {
            return
        }
    }
    #endif
    var pid: pid_t = 0
    let result: Int32
    if endpoint.isDefault {
        result = cterm_spawn_detached_mux(exe, &pid)
    } else {
        result = cterm_spawn_detached_mux_socket(exe, endpoint.path, &pid)
    }
    guard result == 0 else {
        throw MuxServer.ServerError.socket(result)
    }
}

/// Stops the coordinator serving `endpoint` without terminating committed pane holders:
/// sends SIGTERM, then SIGKILL after 3s if the coordinator does not exit.
private func runStop(endpoint: MuxEndpoint) throws {
    let attempt = connectUnixSocket(path: endpoint.path)
    guard attempt.fd >= 0 else {
        guard attempt.err == ENOENT || attempt.err == ECONNREFUSED else {
            throw MuxServer.ServerError.socket(attempt.err)
        }
        print("cterm-mux: not running")
        return
    }
    let pid = cterm_socket_peer_pid(attempt.fd)
    let peerError = errno
    close(attempt.fd)
    guard pid > 1 else { throw MuxServer.ServerError.socket(peerError) }
    func exited(withinMilliseconds limit: Int) -> Bool {
        var waited = 0
        while kill(pid, 0) == 0 || errno != ESRCH {
            if waited >= limit { return false }
            usleep(20_000)
            waited += 20
        }
        return true
    }
    guard kill(pid, SIGTERM) == 0 || errno == ESRCH else {
        throw MuxServer.ServerError.socket(errno)
    }
    if !exited(withinMilliseconds: 3_000) {
        _ = kill(pid, SIGKILL)
        guard exited(withinMilliseconds: 2_000) else {
            throw MuxServer.ServerError.protocolFailure("cterm-mux (PID \(pid)) did not exit")
        }
    }
    print("cterm-mux: stopped PID \(pid)")
}

private func runProxy(endpoint: MuxEndpoint) throws {
    var attempt = connectUnixSocket(path: endpoint.path)
    if attempt.fd < 0 && (attempt.err == ENOENT || attempt.err == ECONNREFUSED) {
        try spawnBackgroundDaemon(endpoint: endpoint)
        for _ in 0..<80 {
            usleep(50_000)
            attempt = connectUnixSocket(path: endpoint.path)
            if attempt.fd >= 0 { break }
            if attempt.err != ENOENT && attempt.err != ECONNREFUSED { break }
        }
    }
    guard attempt.fd >= 0 else {
        throw MuxServer.ServerError.socket(attempt.err)
    }
    defer { close(attempt.fd) }
    let rc = cterm_proxy_stdio_to_socket(attempt.fd)
    if rc != 0 && rc != EPIPE && rc != ECONNRESET {
        throw MuxServer.ServerError.socket(rc)
    }
}

do {
    signal(SIGPIPE, SIG_IGN)
    let parsed = try MuxCommand(
        arguments: CommandLine.arguments,
        environment: ProcessInfo.processInfo.environment
    )
    switch parsed {
    case .version:
        FileHandle.standardOutput.write(Data("\(MuxProtocolVersion.daemonBuildTag)\n".utf8))
    case .serve(let endpoint, let autoStarted):
        if !autoStarted { signal(SIGHUP, SIG_IGN) }
        #if canImport(Darwin)
        // Reap exited detached holder children automatically on macOS (Linux uses double-fork).
        var sa = sigaction()
        sa.__sigaction_u.__sa_handler = SIG_IGN
        sa.sa_flags = SA_NOCLDWAIT
        sigemptyset(&sa.sa_mask)
        _ = sigaction(SIGCHLD, &sa, nil)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1"
        #else
        let version = String(MuxProtocolVersion.daemonBuildTag.dropFirst("cterm-mux ".count))
        #endif
        let server = MuxServer(
            endpoint: endpoint,
            autoStarted: autoStarted,
            programVersion: version,
            executablePath: resolvedExecutablePath()
        )
        // SIGTERM (File > Restart Server, launchctl, systemctl) stops the coordinator
        // non-destructively, preserving committed pane holders.
        signal(SIGTERM, SIG_IGN)
        let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        // `@Sendable`: top-level code is main-actor isolated, but this runs on a global queue.
        terminate.setEventHandler { @Sendable in server.stop() }
        terminate.resume()
        try server.run()
        terminate.cancel()
    case .hold(let socketPath):
        signal(SIGHUP, SIG_IGN)
        let holder = MuxPaneHolder(socketPath: socketPath)
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        let sigterm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        sigterm.setEventHandler { @Sendable in holder.stopAndTerminate() }
        sigint.setEventHandler { @Sendable in holder.stopAndTerminate() }
        sigterm.resume()
        sigint.resume()
        try holder.run()
        sigterm.cancel()
        sigint.cancel()
    case .proxy(let endpoint):
        try runProxy(endpoint: endpoint)
    case .stop(let endpoint):
        try runStop(endpoint: endpoint)
    }
} catch {
    FileHandle.standardError.write(Data("cterm-mux: \(error.localizedDescription)\n".utf8))
    exit(EXIT_FAILURE)
}
