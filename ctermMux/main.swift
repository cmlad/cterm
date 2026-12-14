#if canImport(Darwin)
import Darwin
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
    case proxy(endpoint: MuxEndpoint)

    init(arguments: [String], environment: [String: String]) throws {
        guard arguments.count >= 2 else {
            throw MuxProtocolError.invalidEndpoint(
                "usage: cterm-mux <serve|proxy|version> [--socket PATH] [--auto-started]"
            )
        }
        let subcommand = arguments[1]
        if subcommand == "version" || subcommand == "--version" {
            self = .version
            return
        }
        guard subcommand == "serve" || subcommand == "proxy" else {
            throw MuxProtocolError.invalidEndpoint(
                "usage: cterm-mux <serve|proxy|version> [--socket PATH] [--auto-started]"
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
        if subcommand == "serve" {
            self = .serve(endpoint: endpoint, autoStarted: autoStarted)
        } else {
            self = .proxy(endpoint: endpoint)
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
    #if os(Linux)
    var buffer = [CChar](repeating: 0, count: 4096)
    let count = readlink("/proc/self/exe", &buffer, buffer.count - 1)
    if count > 0 {
        return String(decoding: buffer.prefix(Int(count)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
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
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1"
        #else
        let version = MuxProtocolVersion.daemonBuildTag
        #endif
        let server = MuxServer(endpoint: endpoint, autoStarted: autoStarted, programVersion: version)
        // SIGTERM (File > Restart Server, launchctl) ends panes and releases the endpoint cleanly.
        signal(SIGTERM, SIG_IGN)
        let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        // `@Sendable`: top-level code is main-actor isolated, but this runs on a global queue.
        terminate.setEventHandler { @Sendable in server.stop(terminatePanes: true) }
        terminate.resume()
        try server.run()
        terminate.cancel()
    case .proxy(let endpoint):
        try runProxy(endpoint: endpoint)
    }
} catch {
    FileHandle.standardError.write(Data("cterm-mux: \(error.localizedDescription)\n".utf8))
    exit(EXIT_FAILURE)
}
