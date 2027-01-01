import Darwin
import Foundation

nonisolated enum CliUsageError: LocalizedError {
    case message(String)
    case help(String)

    var errorDescription: String? {
        switch self {
        case .message(let msg): msg
        case .help(let msg): msg
        }
    }
}

private func printStdout(_ text: String) {
    FileHandle.standardOutput.write(Data(text.utf8))
}

private func printStderr(_ text: String) {
    FileHandle.standardError.write(Data(text.utf8))
}

private func printJSON<T: Encodable>(_ value: T) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    var data = try encoder.encode(value)
    data.append(0x0A)
    FileHandle.standardOutput.write(data)
}

private func subcommandHelp(_ command: String) -> String {
    switch command {
    case "hosts": "Usage: cterm hosts [--json]"
    case "ls": "Usage: cterm ls [--json]"
    case "run": "Usage: cterm run [--tab | --split [PANE] [right|down]] [--title T] [--cwd DIR] [--env K=V ...] [--keep-open] [--focus] [--raw | --screen] [--timeout SEC] [--json] (-c CMD | -- ARGV...)"
    case "new": "Usage: cterm new [--title T] [--cwd DIR] [--env K=V ...] [--keep-open] [--focus] [--link [--close-on-eof]] [--json] [-c CMD | -- ARGV...]"
    case "split": "Usage: cterm split [PANE] [right|down] [--ratio R] [--cwd DIR] [--env K=V ...] [--keep-open] [--focus] [--link [--close-on-eof]] [--json] [-c CMD | -- ARGV...]"
    case "attach": "Usage: cterm attach <PANE> [--close-on-eof]"
    case "send": "Usage: cterm send <PANE> [--enter] [--json] [TEXT...]"
    case "read": "Usage: cterm read <PANE> [--scrollback] [--lines N] [--ansi] [--json]"
    case "wait": "Usage: cterm wait <PANE> [--until exit|prompt|output|idle=MS] [--since SEQ] [--timeout SEC] [--json]"
    case "focus": "Usage: cterm focus <PANE> [--json]"
    case "tab": "Usage: cterm tab rename [TAB] <TITLE> [--json]"
    case "close": "Usage: cterm close <PANE...> | --tab <TAB> [--json]"
    case "upload": "Usage: cterm upload <LOCAL> <REMOTE> [-n|--no-clobber] [--timeout SEC] [--json]"
    case "download": "Usage: cterm download <REMOTE> [LOCAL] [-n|--no-clobber] [--timeout SEC] [--json]"
    case "skill": "Usage: cterm skill <print|setup|remove> [--dir PATH]"
    default: mainUsage
    }
}

private func usageHelpError(_ command: String) -> CliUsageError {
    .help(subcommandHelp(command) + "\n")
}

private let mainUsage = """
Usage: cterm [global options] <command> [args...]

Global options:
  -H, --host <HOST>     Target host: local, peer:<name|id>, ssh:<host>, or bare name
      --socket <PATH>   Connect directly to a local cterm-mux Unix socket
  -h, --help            Show help
      --version         Show version

Commands:
  hosts [--json]
  ls [--json]
  run [options] (-c CMD | -- ARGV...)
  new [options] [-c CMD | -- ARGV...]
  split [PANE] [right|down] [options] [-c CMD | -- ARGV...]
  attach <PANE> [--close-on-eof]
  send <PANE> [--enter] [--json] [TEXT...]
  read <PANE> [--scrollback] [--lines N] [--ansi] [--json]
  wait <PANE> [--until exit|prompt|output|idle=MS] [--since SEQ] [--timeout SEC] [--json]
  focus <PANE> [--json]
  tab rename [TAB] <TITLE> [--json]
  close <PANE...> | --tab <TAB> [--json]
  upload <LOCAL> <REMOTE> [-n|--no-clobber] [--timeout SEC] [--json]
  download <REMOTE> [LOCAL] [-n|--no-clobber] [--timeout SEC] [--json]
  skill <print|setup|remove> [--dir PATH]
"""

private func parseEnvPair(_ raw: String) throws -> (String, String) {
    guard let eq = raw.firstIndex(of: "="), eq != raw.startIndex else {
        throw CliUsageError.message("Invalid --env '\(raw)': expected KEY=VALUE.")
    }
    let key = String(raw[..<eq])
    let value = String(raw[raw.index(after: eq)...])
    return (key, value)
}

private func parsePositiveTimeout(_ raw: String) throws -> Double {
    guard let sec = Double(raw), sec.isFinite, sec > 0, sec <= CliLimits.maxTimeoutSeconds else {
        throw CliUsageError.message(
            "--timeout requires a finite number of seconds between 0 and \(Int(CliLimits.maxTimeoutSeconds))"
        )
    }
    return sec
}

private func parseAxis(_ raw: String) -> MuxSplitAxis? {
    switch raw.lowercased() {
    case "right", "horizontal", "h": .sideBySide
    case "down", "vertical", "v": .stacked
    default: nil
    }
}

private struct CommonLaunchOptions {
    var cwd: String?
    var env: [String: String] = [:]
    var keepOpen = false
    var focus = false
    var json = false
    var command: [String]?
    var shellCommand: String?

    /// Attempts to consume a shared launch option at `args[index]`, advancing `index`.
    mutating func consume(commandName: String, args: [String], index: inout Int) throws -> Bool {
        let arg = args[index]
        switch arg {
        case "-h", "--help":
            throw usageHelpError(commandName)
        case "--cwd":
            guard index + 1 < args.count else { throw CliUsageError.message("--cwd requires a path") }
            cwd = args[index + 1]
            index += 2
            return true
        case "--env":
            guard index + 1 < args.count else { throw CliUsageError.message("--env requires KEY=VALUE") }
            let (k, v) = try parseEnvPair(args[index + 1])
            env[k] = v
            index += 2
            return true
        case "--keep-open":
            keepOpen = true
            index += 1
            return true
        case "--focus":
            focus = true
            index += 1
            return true
        case "--json":
            json = true
            index += 1
            return true
        case "-c":
            guard index + 1 < args.count else { throw CliUsageError.message("-c requires a shell command") }
            shellCommand = args[index + 1]
            index += 2
            return true
        case "--":
            command = Array(args[(index + 1)...])
            index = args.count
            return true
        default:
            return false
        }
    }

    func validateCommand(required: Bool) throws {
        if command != nil && shellCommand != nil {
            throw CliUsageError.message("Cannot combine -c and -- ARGV.")
        }
        if let cmd = command, cmd.isEmpty {
            throw CliUsageError.message("Command after '--' cannot be empty.")
        }
        if let sc = shellCommand, sc.isEmpty {
            throw CliUsageError.message("Command for '-c' cannot be empty.")
        }
        if required && command == nil && shellCommand == nil {
            throw CliUsageError.message("Specify a command via '-c CMD' or '-- ARGV...'.")
        }
    }

    func makePaneLaunch(
        initialSize: MuxPaneSize = .initial,
        forkSocketPath: String? = nil
    ) -> MuxPaneLaunch {
        MuxPaneLaunch(
            paneID: MuxPaneID(),
            inheritWorkingDirectoryFrom: nil,
            initialSize: initialSize,
            forkSocketPath: forkSocketPath,
            workingDirectory: cwd,
            command: command,
            shellCommand: shellCommand,
            environment: env.isEmpty ? nil : env,
            keepOpen: keepOpen ? true : nil
        )
    }
}

private func formatShortID(_ id: UUID) -> String {
    String(id.uuidString.prefix(8)).lowercased()
}

// MARK: - Subcommands

private func runHosts(args: [String]) throws -> Int32 {
    var json = false
    for arg in args {
        switch arg {
        case "--json": json = true
        case "-h", "--help": throw usageHelpError("hosts")
        default: throw CliUsageError.message("Unknown option for hosts: \(arg)")
        }
    }
    let hosts = try HostResolver.discoverHosts()
    if json {
        try printJSON(hosts)
        return 0
    }
    for host in hosts {
        var cols = [host.name, host.transport, host.source]
        if let nodeID = host.nodeID {
            cols.append(String(nodeID.prefix(12)))
        }
        if let addr = host.address {
            cols.append(addr)
        }
        printStdout(cols.joined(separator: "\t") + "\n")
    }
    return 0
}

private struct ListPaneJSON: Encodable {
    let windowID: String
    let tabID: String
    let tabTitle: String?
    let paneID: String
    let focused: Bool
    let selectedTab: Bool
    let activeWindow: Bool
    let title: String
    let workingDirectory: String?
    let executable: String?
    let foregroundPID: Int32?
    let rows: UInt16
    let columns: UInt16
    let exitedStatus: Int32?
    let keepOpen: Bool
    let atPrompt: Bool
    let lastOutputAgeMs: Int
}

private func runLs(conn: ControlConnection, args: [String]) throws -> Int32 {
    var json = false
    for arg in args {
        switch arg {
        case "--json": json = true
        case "-h", "--help": throw usageHelpError("ls")
        default: throw CliUsageError.message("Unknown option for ls: \(arg)")
        }
    }
    let (manifest, panes) = try conn.list()
    let byID = Dictionary(uniqueKeysWithValues: panes.map { ($0.paneID, $0) })
    let activeWindowID = manifest.effectiveActiveWindowID

    var items: [ListPaneJSON] = []
    for window in manifest.windows where window.isQuickOmp != true {
        let isActiveWindow = window.id == activeWindowID
        for tab in window.tabs {
            let isSelectedTab = tab.id == window.selectedTabID
            for paneID in tab.root.paneIDs {
                let s = byID[paneID]
                items.append(ListPaneJSON(
                    windowID: window.id.rawValue.uuidString,
                    tabID: tab.id.rawValue.uuidString,
                    tabTitle: tab.customTitle,
                    paneID: paneID.rawValue.uuidString,
                    focused: isActiveWindow && isSelectedTab && tab.focusedPaneID == paneID,
                    selectedTab: isSelectedTab,
                    activeWindow: isActiveWindow,
                    title: s?.title ?? "",
                    workingDirectory: s?.workingDirectory,
                    executable: s?.executableBasename,
                    foregroundPID: s?.foregroundPID,
                    rows: s?.size.rows ?? 0,
                    columns: s?.size.columns ?? 0,
                    exitedStatus: s?.exitedStatus,
                    keepOpen: s?.keepOpen ?? false,
                    atPrompt: s?.atPrompt ?? false,
                    lastOutputAgeMs: s?.lastOutputAgeMs ?? 0
                ))
            }
        }
    }

    if json {
        try printJSON(items)
        return 0
    }
    if items.isEmpty {
        printStdout("(no panes)\n")
        return 0
    }
    for item in items {
        let marker = item.focused ? "*" : " "
        let shortPane = String(item.paneID.prefix(8)).lowercased()
        let shortTab = String(item.tabID.prefix(8)).lowercased()
        let title = item.tabTitle ?? (item.title.isEmpty ? (item.executable ?? "-") : item.title)
        let state = item.exitedStatus.map { "exited(\($0))" } ?? (item.executable ?? "running")
        let cwd = item.workingDirectory ?? "-"
        printStdout("\(marker) \(shortPane)\ttab:\(shortTab)\t\(title)\t\(state)\t\(cwd)\n")
    }
    return 0
}

private struct RunResultJSON: Encodable {
    let paneID: String
    let tabID: String
    let windowID: String
    let exitCode: Int32
    let timedOut: Bool
    let output: String?
    let outputBase64: String?
}

private func runOneshotCommand(conn: ControlConnection, args: [String]) throws -> Int32 {
    var useSplit = false
    var splitTarget: String?
    var splitAxis: MuxSplitAxis = .sideBySide
    var title: String?
    var outputMode: OneshotOutputMode = .normalized
    var timeoutSeconds: Double?
    var common = CommonLaunchOptions()

    var i = 0
    while i < args.count {
        if try common.consume(commandName: "run", args: args, index: &i) { continue }
        let arg = args[i]
        switch arg {
        case "--tab":
            useSplit = false
            i += 1
        case "--split":
            useSplit = true
            i += 1
            if i < args.count, !args[i].hasPrefix("-") {
                if let axis = parseAxis(args[i]) {
                    splitAxis = axis
                    i += 1
                } else {
                    splitTarget = args[i]
                    i += 1
                    if i < args.count, let axis = parseAxis(args[i]) {
                        splitAxis = axis
                        i += 1
                    }
                }
            }
        case "--title":
            guard i + 1 < args.count else { throw CliUsageError.message("--title requires a value") }
            title = args[i + 1]
            i += 2
        case "--raw":
            if outputMode == .screen {
                throw CliUsageError.message("Cannot combine --raw and --screen.")
            }
            outputMode = .raw
            i += 1
        case "--screen":
            if outputMode == .raw {
                throw CliUsageError.message("Cannot combine --raw and --screen.")
            }
            outputMode = .screen
            i += 1
        case "--timeout":
            guard i + 1 < args.count else {
                throw CliUsageError.message("--timeout requires a positive number of seconds")
            }
            timeoutSeconds = try parsePositiveTimeout(args[i + 1])
            i += 2
        default:
            throw CliUsageError.message("Unknown option for run: \(arg)")
        }
    }

    try common.validateCommand(required: true)
    let launch = common.makePaneLaunch()

    let created: (windowID: MuxWindowID, tabID: MuxTabID, paneID: MuxPaneID)
    if useSplit {
        let (manifest, panes) = try conn.list()
        let selector = splitTarget ?? "@self"
        let targetPaneID = try PaneAddressResolver.resolvePane(selector, manifest: manifest, panes: panes)
        created = try conn.splitPane(
            targetPaneID: targetPaneID,
            axis: splitAxis,
            ratio: nil,
            launch: launch,
            focus: common.focus,
            subscribe: true,
            ephemeral: !common.keepOpen
        )
    } else {
        let (manifest, _) = try conn.list()
        let windowID = PaneAddressResolver.defaultWindowID(manifest: manifest)
        created = try conn.createTab(
            windowID: windowID,
            title: title,
            launch: launch,
            focus: common.focus,
            subscribe: true,
            ephemeral: !common.keepOpen
        )
    }

    let result = try conn.runOneshot(
        paneID: created.paneID,
        mode: outputMode,
        timeoutSeconds: timeoutSeconds,
        keepOpen: common.keepOpen,
        streamToStdout: !common.json
    )
    if common.json {
        try printJSON(RunResultJSON(
            paneID: created.paneID.rawValue.uuidString,
            tabID: created.tabID.rawValue.uuidString,
            windowID: created.windowID.rawValue.uuidString,
            exitCode: result.exitCode,
            timedOut: result.timedOut,
            output: outputMode == .raw ? nil : String(decoding: result.output, as: UTF8.self),
            outputBase64: outputMode == .raw ? result.output.base64EncodedString() : nil
        ))
    }
    return result.exitCode
}

private struct CreatedPaneJSON: Encodable {
    let windowID: String
    let tabID: String
    let paneID: String
}

private func finishCreatedPane(
    conn: ControlConnection,
    created: (windowID: MuxWindowID, tabID: MuxTabID, paneID: MuxPaneID),
    link: Bool,
    closeOnEOF: Bool,
    json: Bool
) throws -> Int32 {
    if link {
        return try conn.runLink(paneID: created.paneID, closeOnEOF: closeOnEOF)
    }
    if json {
        try printJSON(CreatedPaneJSON(
            windowID: created.windowID.rawValue.uuidString,
            tabID: created.tabID.rawValue.uuidString,
            paneID: created.paneID.rawValue.uuidString
        ))
    } else {
        printStdout("\(created.paneID.rawValue.uuidString)\n")
    }
    return 0
}

private func runNew(conn: ControlConnection, args: [String]) throws -> Int32 {
    var title: String?
    var link = false
    var closeOnEOF = false
    var common = CommonLaunchOptions()

    var i = 0
    while i < args.count {
        if try common.consume(commandName: "new", args: args, index: &i) { continue }
        let arg = args[i]
        switch arg {
        case "--title":
            guard i + 1 < args.count else { throw CliUsageError.message("--title requires a value") }
            title = args[i + 1]
            i += 2
        case "--link":
            link = true
            i += 1
        case "--close-on-eof":
            closeOnEOF = true
            i += 1
        default:
            throw CliUsageError.message("Unknown option for new: \(arg)")
        }
    }

    if closeOnEOF && !link {
        throw CliUsageError.message("--close-on-eof requires --link.")
    }
    if common.json && link {
        throw CliUsageError.message("Cannot combine --json with --link.")
    }
    try common.validateCommand(required: false)

    let launch = common.makePaneLaunch(
        initialSize: link ? cliTerminalWindowSize() : .initial,
        forkSocketPath: conn.defaultLocalForkSocketPath
    )
    let (manifest, _) = try conn.list()
    let windowID = PaneAddressResolver.defaultWindowID(manifest: manifest)
    let created = try conn.createTab(
        windowID: windowID,
        title: title,
        launch: launch,
        focus: common.focus,
        subscribe: link,
        ephemeral: false
    )
    return try finishCreatedPane(conn: conn, created: created, link: link, closeOnEOF: closeOnEOF, json: common.json)
}

private func runSplit(conn: ControlConnection, args: [String]) throws -> Int32 {
    var targetSelector: String?
    var axis: MuxSplitAxis = .sideBySide
    var ratio: Double?
    var link = false
    var closeOnEOF = false
    var common = CommonLaunchOptions()

    var i = 0
    while i < args.count {
        if try common.consume(commandName: "split", args: args, index: &i) { continue }
        let arg = args[i]
        switch arg {
        case "--ratio":
            guard i + 1 < args.count, let r = Double(args[i + 1]), r.isFinite, r > 0, r < 1 else {
                throw CliUsageError.message("--ratio requires a number strictly between 0 and 1")
            }
            ratio = r
            i += 2
        case "--link":
            link = true
            i += 1
        case "--close-on-eof":
            closeOnEOF = true
            i += 1
        default:
            if arg.hasPrefix("-") {
                throw CliUsageError.message("Unknown option for split: \(arg)")
            }
            if let parsedAxis = parseAxis(arg) {
                axis = parsedAxis
            } else if targetSelector == nil {
                targetSelector = arg
            } else {
                throw CliUsageError.message("Unexpected positional argument for split: \(arg)")
            }
            i += 1
        }
    }

    if closeOnEOF && !link {
        throw CliUsageError.message("--close-on-eof requires --link.")
    }
    if common.json && link {
        throw CliUsageError.message("Cannot combine --json with --link.")
    }
    try common.validateCommand(required: false)

    let selector: String
    if let targetSelector {
        selector = targetSelector
    } else if PaneAddressResolver.selfPaneID() != nil {
        selector = "@self"
    } else {
        throw CliUsageError.message("split requires an explicit PANE target when not running inside a cterm pane.")
    }

    let (manifest, panes) = try conn.list()
    let targetPaneID = try PaneAddressResolver.resolvePane(selector, manifest: manifest, panes: panes)

    let launch = common.makePaneLaunch(
        initialSize: link ? cliTerminalWindowSize() : .initial,
        forkSocketPath: conn.defaultLocalForkSocketPath
    )
    let created = try conn.splitPane(
        targetPaneID: targetPaneID,
        axis: axis,
        ratio: ratio,
        launch: launch,
        focus: common.focus,
        subscribe: link,
        ephemeral: false
    )
    return try finishCreatedPane(conn: conn, created: created, link: link, closeOnEOF: closeOnEOF, json: common.json)
}

private func runAttach(conn: ControlConnection, args: [String]) throws -> Int32 {
    var selector: String?
    var closeOnEOF = false
    for arg in args {
        switch arg {
        case "-h", "--help":
            throw usageHelpError("attach")
        case "--close-on-eof":
            closeOnEOF = true
        case "--json":
            throw CliUsageError.message("--json is not supported with attach.")
        default:
            if arg.hasPrefix("-") {
                throw CliUsageError.message("Unknown option for attach: \(arg)")
            }
            if selector == nil {
                selector = arg
            } else {
                throw CliUsageError.message("Unexpected argument for attach: \(arg)")
            }
        }
    }
    guard let selector else {
        throw CliUsageError.message("attach requires an explicit <PANE> target.")
    }
    let (manifest, panes) = try conn.list()
    let paneID = try PaneAddressResolver.resolvePane(selector, manifest: manifest, panes: panes)
    _ = try conn.subscribe(paneID: paneID, includeScreen: true)
    return try conn.runLink(paneID: paneID, closeOnEOF: closeOnEOF)
}

private struct SendResultJSON: Encodable {
    let ok: Bool
    let paneID: String
    let outputSeq: UInt64?
}

private func runSend(conn: ControlConnection, args: [String]) throws -> Int32 {
    var selector: String?
    var enter = false
    var json = false
    var textParts: [String] = []
    var readFromStdin = false

    var i = 0
    while i < args.count {
        let arg = args[i]
        if selector == nil {
            switch arg {
            case "-h", "--help":
                throw usageHelpError("send")
            case "--enter":
                enter = true
            case "--json":
                json = true
            default:
                if arg.hasPrefix("-") {
                    throw CliUsageError.message("Unknown option for send: \(arg)")
                }
                selector = arg
            }
        } else {
            switch arg {
            case "--enter" where textParts.isEmpty:
                enter = true
            case "--json" where textParts.isEmpty:
                json = true
            case "--":
                textParts.append(contentsOf: args[(i + 1)...])
                i = args.count
                continue
            case "-" where textParts.isEmpty && i == args.count - 1:
                readFromStdin = true
            default:
                textParts.append(arg)
            }
        }
        i += 1
    }

    guard let selector else {
        throw CliUsageError.message("send requires an explicit <PANE> target.")
    }

    var payload = Data()
    if readFromStdin || (textParts.isEmpty && isatty(STDIN_FILENO) == 0) {
        payload = FileHandle.standardInput.readDataToEndOfFile()
    } else if !textParts.isEmpty {
        payload = Data(textParts.joined(separator: " ").utf8)
    }
    if enter {
        payload.append(0x0D)
    }
    guard !payload.isEmpty else {
        throw CliUsageError.message("send requires TEXT, --enter, or piped stdin.")
    }

    let (manifest, panes) = try conn.list()
    let paneID = try PaneAddressResolver.resolvePane(selector, manifest: manifest, panes: panes)
    let outputSeq = try conn.sendInput(paneID: paneID, data: payload)
    if json {
        try printJSON(SendResultJSON(ok: true, paneID: paneID.rawValue.uuidString, outputSeq: outputSeq))
    }
    return 0
}

private struct ReadScreenJSON: Encodable {
    let paneID: String
    let rows: UInt16
    let columns: UInt16
    let scrollbackRows: Int
    let exitedStatus: Int32?
    let text: String
}

private func runRead(conn: ControlConnection, args: [String]) throws -> Int32 {
    var selector: String?
    var scrollback = false
    var lines: Int?
    var ansi = false
    var json = false

    var i = 0
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "-h", "--help":
            throw usageHelpError("read")
        case "--scrollback":
            scrollback = true
            i += 1
        case "--lines":
            guard i + 1 < args.count, let n = Int(args[i + 1]), n > 0 else {
                throw CliUsageError.message("--lines requires a positive integer")
            }
            lines = n
            i += 2
        case "--ansi":
            ansi = true
            i += 1
        case "--json":
            json = true
            i += 1
        default:
            if arg.hasPrefix("-") {
                throw CliUsageError.message("Unknown option for read: \(arg)")
            }
            if selector == nil {
                selector = arg
            } else {
                throw CliUsageError.message("Unexpected argument for read: \(arg)")
            }
            i += 1
        }
    }

    guard let selector else {
        throw CliUsageError.message("read requires an explicit <PANE> target.")
    }
    let (manifest, panes) = try conn.list()
    let paneID = try PaneAddressResolver.resolvePane(selector, manifest: manifest, panes: panes)
    let result = try conn.readScreen(
        paneID: paneID,
        format: ansi ? .vt : .plain,
        scrollback: scrollback,
        lines: lines
    )

    if json {
        try printJSON(ReadScreenJSON(
            paneID: paneID.rawValue.uuidString,
            rows: result.rows,
            columns: result.columns,
            scrollbackRows: result.scrollbackRows,
            exitedStatus: result.exitedStatus,
            text: String(decoding: result.data, as: UTF8.self)
        ))
    } else {
        try cliWriteAllFD(STDOUT_FILENO, result.data)
        if let last = result.data.last, last != 0x0A {
            try cliWriteAllFD(STDOUT_FILENO, Data([0x0A]))
        }
    }
    return 0
}

private struct WaitResultJSON: Encodable {
    let paneID: String
    let reason: String
    let exitedStatus: Int32?
}

private func parseWaitCondition(_ raw: String) throws -> WaitCondition {
    if raw == "exit" { return .exit }
    if raw == "prompt" { return .prompt }
    if raw == "output" { return .output }
    if raw.hasPrefix("idle=") {
        let msStr = String(raw.dropFirst("idle=".count))
        guard let ms = Int(msStr), ms > 0, ms <= CliLimits.maxIdleMs else {
            throw CliUsageError.message(
                "Invalid --until '\(raw)': idle milliseconds must be between 1 and \(CliLimits.maxIdleMs)."
            )
        }
        return .idle(ms: ms)
    }
    throw CliUsageError.message("Invalid --until '\(raw)': expected exit, prompt, output, or idle=MS.")
}

private func runWait(conn: ControlConnection, args: [String]) throws -> Int32 {
    var selector: String?
    var condition: WaitCondition = .exit
    var sinceSeq: UInt64?
    var timeoutSeconds: Double?
    var json = false

    var i = 0
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "-h", "--help":
            throw usageHelpError("wait")
        case "--until":
            guard i + 1 < args.count else { throw CliUsageError.message("--until requires a condition") }
            condition = try parseWaitCondition(args[i + 1])
            i += 2
        case "--since":
            guard i + 1 < args.count, let seq = UInt64(args[i + 1]) else {
                throw CliUsageError.message("--since requires a non-negative integer outputSeq")
            }
            sinceSeq = seq
            i += 2
        case "--timeout":
            guard i + 1 < args.count else {
                throw CliUsageError.message("--timeout requires a positive number of seconds")
            }
            timeoutSeconds = try parsePositiveTimeout(args[i + 1])
            i += 2
        case "--json":
            json = true
            i += 1
        default:
            if arg.hasPrefix("-") {
                throw CliUsageError.message("Unknown option for wait: \(arg)")
            }
            if selector == nil {
                selector = arg
            } else {
                throw CliUsageError.message("Unexpected argument for wait: \(arg)")
            }
            i += 1
        }
    }

    guard let selector else {
        throw CliUsageError.message("wait requires an explicit <PANE> target.")
    }
    if sinceSeq != nil && condition != .output {
        throw CliUsageError.message("--since is only valid with --until output.")
    }
    let (manifest, panes) = try conn.list()
    let paneID = try PaneAddressResolver.resolvePane(selector, manifest: manifest, panes: panes)
    let outcome = try conn.waitForCondition(
        paneID: paneID,
        condition: condition,
        sinceSeq: sinceSeq,
        timeoutSeconds: timeoutSeconds
    )

    if json {
        try printJSON(WaitResultJSON(
            paneID: paneID.rawValue.uuidString,
            reason: outcome.reason,
            exitedStatus: outcome.paneExitStatus
        ))
    } else if outcome.exitCode != 0 {
        printStderr("cterm wait: \(outcome.reason)\n")
    }
    return outcome.exitCode
}

private struct OkResultJSON: Encodable {
    let ok: Bool
    let target: String
}

private func runFocus(conn: ControlConnection, args: [String]) throws -> Int32 {
    var selector: String?
    var json = false
    for arg in args {
        switch arg {
        case "-h", "--help":
            throw usageHelpError("focus")
        case "--json":
            json = true
        default:
            if arg.hasPrefix("-") {
                throw CliUsageError.message("Unknown option for focus: \(arg)")
            }
            if selector == nil {
                selector = arg
            } else {
                throw CliUsageError.message("Unexpected argument for focus: \(arg)")
            }
        }
    }
    guard let selector else {
        throw CliUsageError.message("focus requires an explicit <PANE> target.")
    }
    let (manifest, panes) = try conn.list()
    let paneID = try PaneAddressResolver.resolvePane(selector, manifest: manifest, panes: panes)
    try conn.focus(paneID: paneID)
    if json {
        try printJSON(OkResultJSON(ok: true, target: paneID.rawValue.uuidString))
    }
    return 0
}

private func runTab(conn: ControlConnection, args: [String]) throws -> Int32 {
    guard let sub = args.first else {
        throw CliUsageError.message(subcommandHelp("tab"))
    }
    if sub == "-h" || sub == "--help" {
        throw usageHelpError("tab")
    }
    guard sub == "rename" else {
        throw CliUsageError.message("Unknown tab subcommand '\(sub)'. Expected: rename")
    }

    var json = false
    var positionals: [String] = []
    for arg in args.dropFirst() {
        switch arg {
        case "-h", "--help":
            throw usageHelpError("tab")
        case "--json":
            json = true
        default:
            if arg.hasPrefix("-") {
                throw CliUsageError.message("Unknown option for tab rename: \(arg)")
            }
            positionals.append(arg)
        }
    }

    let tabSelector: String
    let newTitle: String
    switch positionals.count {
    case 1:
        guard PaneAddressResolver.selfPaneID() != nil else {
            throw CliUsageError.message("tab rename requires an explicit TAB target when not running inside a cterm pane.")
        }
        tabSelector = "@self"
        newTitle = positionals[0]
    case 2:
        tabSelector = positionals[0]
        newTitle = positionals[1]
    default:
        throw CliUsageError.message(subcommandHelp("tab"))
    }

    let (manifest, panes) = try conn.list()
    let resolved = try PaneAddressResolver.resolveTab(tabSelector, manifest: manifest, panes: panes)
    try conn.renameTab(tabID: resolved.tab.id, title: newTitle)
    if json {
        try printJSON(OkResultJSON(ok: true, target: resolved.tab.id.rawValue.uuidString))
    }
    return 0
}

private struct CloseResultJSON: Encodable {
    let ok: Bool
    let closedPaneIDs: [String]
}

private func runClose(conn: ControlConnection, args: [String]) throws -> Int32 {
    var tabSelector: String?
    var paneSelectors: [String] = []
    var json = false

    var i = 0
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "-h", "--help":
            throw usageHelpError("close")
        case "--tab":
            guard i + 1 < args.count else { throw CliUsageError.message("--tab requires a TAB selector") }
            tabSelector = args[i + 1]
            i += 2
        case "--json":
            json = true
            i += 1
        default:
            if arg.hasPrefix("-") {
                throw CliUsageError.message("Unknown option for close: \(arg)")
            }
            paneSelectors.append(arg)
            i += 1
        }
    }

    if tabSelector != nil && !paneSelectors.isEmpty {
        throw CliUsageError.message("Cannot combine --tab with pane selectors.")
    }
    guard tabSelector != nil || !paneSelectors.isEmpty else {
        throw CliUsageError.message("close requires an explicit <PANE...> or --tab <TAB> target.")
    }

    let (manifest, panes) = try conn.list()
    var targetIDs: [MuxPaneID] = []
    if let tabSelector {
        let resolved = try PaneAddressResolver.resolveTab(tabSelector, manifest: manifest, panes: panes)
        targetIDs = resolved.tab.root.paneIDs
    } else {
        var seen = Set<MuxPaneID>()
        for selector in paneSelectors {
            let id = try PaneAddressResolver.resolvePane(selector, manifest: manifest, panes: panes)
            if seen.insert(id).inserted {
                targetIDs.append(id)
            }
        }
    }

    try conn.closePanes(targetIDs)
    if json {
        try printJSON(CloseResultJSON(ok: true, closedPaneIDs: targetIDs.map(\.rawValue.uuidString)))
    }
    return 0
}

private struct FileTransferResultJSON: Encodable {
    let ok: Bool
    let localPath: String
    let remotePath: String
    let bytes: UInt64
}

private func runUpload(conn: ControlConnection, args: [String]) throws -> Int32 {
    var overwrite = true
    var timeout: Double?
    var json = false
    var positionals: [String] = []
    var endOfOptions = false

    var i = 0
    while i < args.count {
        let arg = args[i]
        if endOfOptions {
            positionals.append(arg)
            i += 1
            continue
        }
        switch arg {
        case "-h", "--help":
            throw usageHelpError("upload")
        case "-n", "--no-clobber":
            overwrite = false
            i += 1
        case "--timeout":
            guard i + 1 < args.count else { throw CliUsageError.message("--timeout requires seconds") }
            timeout = try parsePositiveTimeout(args[i + 1])
            i += 2
        case "--json":
            json = true
            i += 1
        case "--":
            endOfOptions = true
            i += 1
        default:
            if arg.hasPrefix("-") {
                throw CliUsageError.message("Unknown option for upload: \(arg)")
            }
            positionals.append(arg)
            i += 1
        }
    }

    guard positionals.count == 2 else {
        throw CliUsageError.message(subcommandHelp("upload"))
    }
    let result = try conn.uploadFile(
        localPath: positionals[0],
        remotePath: positionals[1],
        overwrite: overwrite,
        timeoutSeconds: timeout
    )
    if json {
        try printJSON(FileTransferResultJSON(
            ok: true,
            localPath: result.localPath,
            remotePath: result.remotePath,
            bytes: result.bytes
        ))
    } else {
        printStdout("Uploaded \(result.bytes) bytes -> \(result.remotePath)\n")
    }
    return 0
}

private func runDownload(conn: ControlConnection, args: [String]) throws -> Int32 {
    var overwrite = true
    var timeout: Double?
    var json = false
    var positionals: [String] = []
    var endOfOptions = false

    var i = 0
    while i < args.count {
        let arg = args[i]
        if endOfOptions {
            positionals.append(arg)
            i += 1
            continue
        }
        switch arg {
        case "-h", "--help":
            throw usageHelpError("download")
        case "-n", "--no-clobber":
            overwrite = false
            i += 1
        case "--timeout":
            guard i + 1 < args.count else { throw CliUsageError.message("--timeout requires seconds") }
            timeout = try parsePositiveTimeout(args[i + 1])
            i += 2
        case "--json":
            json = true
            i += 1
        case "--":
            endOfOptions = true
            i += 1
        default:
            if arg.hasPrefix("-") {
                throw CliUsageError.message("Unknown option for download: \(arg)")
            }
            positionals.append(arg)
            i += 1
        }
    }

    guard positionals.count == 1 || positionals.count == 2 else {
        throw CliUsageError.message(subcommandHelp("download"))
    }
    let result = try conn.downloadFile(
        remotePath: positionals[0],
        localPath: positionals.count == 2 ? positionals[1] : nil,
        overwrite: overwrite,
        timeoutSeconds: timeout
    )
    if json {
        try printJSON(FileTransferResultJSON(
            ok: true,
            localPath: result.localPath,
            remotePath: result.remotePath,
            bytes: result.bytes
        ))
    } else {
        printStdout("Downloaded \(result.bytes) bytes -> \(result.localPath)\n")
    }
    return 0
}

private func runSkill(args: [String]) throws -> Int32 {
    guard let sub = args.first else {
        throw CliUsageError.message(subcommandHelp("skill"))
    }
    if sub == "-h" || sub == "--help" {
        throw usageHelpError("skill")
    }
    var customDir: String?
    var i = 1
    while i < args.count {
        switch args[i] {
        case "--dir":
            guard i + 1 < args.count else { throw CliUsageError.message("--dir requires a path") }
            customDir = (args[i + 1] as NSString).expandingTildeInPath
            i += 2
        case "-h", "--help":
            throw usageHelpError("skill")
        default:
            throw CliUsageError.message("Unknown option for skill \(sub): \(args[i])")
        }
    }

    switch sub {
    case "print":
        printStdout(SkillInstaller.skillContent)
        return 0
    case "setup":
        let path = try SkillInstaller.install(directory: customDir)
        printStdout("Installed cterm skill at \(path)\n")
        return 0
    case "remove":
        let result = try SkillInstaller.remove(directory: customDir)
        if result.removed {
            printStdout("Removed cterm skill at \(result.path)\n")
        } else {
            printStdout("No cterm skill found at \(result.path)\n")
        }
        return 0
    default:
        throw CliUsageError.message("Unknown skill subcommand '\(sub)'. Expected: print, setup, remove.")
    }
}

// MARK: - Entry Point

private func runCLI() -> Int32 {
    signal(SIGPIPE, SIG_IGN)
    let allArgs = Array(CommandLine.arguments.dropFirst())
    var hostArg: String?
    var socketArg: String?
    var index = 0

    while index < allArgs.count {
        let arg = allArgs[index]
        switch arg {
        case "-H", "--host":
            guard index + 1 < allArgs.count else {
                printStderr("cterm: \(arg) requires a host argument\n")
                return 1
            }
            hostArg = allArgs[index + 1]
            index += 2
        case "--socket":
            guard index + 1 < allArgs.count else {
                printStderr("cterm: --socket requires a path\n")
                return 1
            }
            socketArg = allArgs[index + 1]
            index += 2
        case "-h", "--help":
            printStdout(mainUsage + "\n")
            return 0
        case "--version":
            printStdout("cterm (\(MuxProtocolVersion.daemonBuildTag))\n")
            return 0
        default:
            if arg.hasPrefix("-") {
                printStderr("cterm: unknown global option '\(arg)'\n")
                return 1
            }
            let command = arg
            let subArgs = Array(allArgs[(index + 1)...])
            do {
                switch command {
                case "hosts":
                    return try runHosts(args: subArgs)
                case "skill":
                    return try runSkill(args: subArgs)
                case "ls", "run", "new", "split", "attach", "send", "read", "wait", "focus", "tab", "close", "upload", "download":
                    if subArgs.first == "-h" || subArgs.first == "--help" {
                        printStdout(subcommandHelp(command) + "\n")
                        return 0
                    }
                    let resolved = try HostResolver.resolve(hostArg: hostArg, socketArg: socketArg)
                    let conn = try ControlConnection(host: resolved)
                    defer { conn.close() }
                    switch command {
                    case "ls": return try runLs(conn: conn, args: subArgs)
                    case "run": return try runOneshotCommand(conn: conn, args: subArgs)
                    case "new": return try runNew(conn: conn, args: subArgs)
                    case "split": return try runSplit(conn: conn, args: subArgs)
                    case "attach": return try runAttach(conn: conn, args: subArgs)
                    case "send": return try runSend(conn: conn, args: subArgs)
                    case "read": return try runRead(conn: conn, args: subArgs)
                    case "wait": return try runWait(conn: conn, args: subArgs)
                    case "focus": return try runFocus(conn: conn, args: subArgs)
                    case "tab": return try runTab(conn: conn, args: subArgs)
                    case "close": return try runClose(conn: conn, args: subArgs)
                    case "upload": return try runUpload(conn: conn, args: subArgs)
                    case "download": return try runDownload(conn: conn, args: subArgs)
                    default: return 1
                    }
                default:
                    printStderr("cterm: unknown command '\(command)'\n\n\(mainUsage)\n")
                    return 1
                }
            } catch CliUsageError.help(let text) {
                printStdout(text)
                return 0
            } catch {
                printStderr("cterm: \(error.localizedDescription)\n")
                return 1
            }
        }
    }

    printStdout(mainUsage + "\n")
    return 0
}

exit(runCLI())
