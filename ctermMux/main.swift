import Darwin
import Foundation

private struct MuxArguments {
    let endpoint: MuxEndpoint
    let autoStarted: Bool

    init(arguments: [String], environment: [String: String]) throws {
        guard arguments.count >= 2, arguments[1] == "serve" else {
            throw MuxProtocolError.invalidEndpoint("usage: cterm-mux serve [--socket PATH] [--auto-started]")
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
        endpoint = try MuxEndpoint.resolve(arguments: endpointArguments, environment: environment)
        self.autoStarted = autoStarted
    }
}

do {
    let parsed = try MuxArguments(
        arguments: CommandLine.arguments,
        environment: ProcessInfo.processInfo.environment
    )
    if !parsed.autoStarted { signal(SIGHUP, SIG_IGN) }
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1"
    let server = MuxServer(endpoint: parsed.endpoint, autoStarted: parsed.autoStarted, programVersion: version)
    signal(SIGPIPE, SIG_IGN)
    try server.run()
} catch {
    FileHandle.standardError.write(Data("cterm-mux: \(error.localizedDescription)\n".utf8))
    exit(EXIT_FAILURE)
}
