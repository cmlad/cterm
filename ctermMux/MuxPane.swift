#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import CMuxProcess
import Dispatch
import Musl
#else
import CMuxProcess
import Dispatch
import Glibc
#endif
import Foundation
import GhosttyVt

nonisolated private final class MuxPaneCallbackBox: @unchecked Sendable {
    weak var pane: MuxPane?
}

nonisolated private final class MuxCheckpointSpool: @unchecked Sendable {
    let fd: Int32
    init(fd: Int32) { self.fd = fd }
}

nonisolated private final class MuxBoundedBuffer: @unchecked Sendable {
    let limit: Int
    var data = Data()
    var overflowed = false
    init(limit: Int) { self.limit = limit }
}

nonisolated private func muxCheckpointWrite(
    _ userdata: UnsafeMutableRawPointer?,
    _ bytes: UnsafePointer<UInt8>?,
    _ count: Int
) -> Bool {
    guard let userdata, let bytes else { return false }
    let spool = Unmanaged<MuxCheckpointSpool>.fromOpaque(userdata).takeUnretainedValue()
    var offset = 0
    while offset < count {
        let written = write(spool.fd, bytes.advanced(by: offset), count - offset)
        if written > 0 { offset += written; continue }
        if written < 0, errno == EINTR { continue }
        return false
    }
    return true
}

nonisolated private func muxBoundedBufferWrite(
    _ userdata: UnsafeMutableRawPointer?,
    _ bytes: UnsafePointer<UInt8>?,
    _ count: Int
) -> Bool {
    guard let userdata else { return false }
    guard count > 0, let bytes else { return true }
    let buffer = Unmanaged<MuxBoundedBuffer>.fromOpaque(userdata).takeUnretainedValue()
    guard count <= buffer.limit - buffer.data.count else {
        buffer.overflowed = true
        return false
    }
    buffer.data.append(bytes, count: count)
    return true
}

nonisolated private func muxPaneWritePty(
    _ terminal: GhosttyTerminal?,
    _ userdata: UnsafeMutableRawPointer?,
    _ bytes: UnsafePointer<UInt8>?,
    _ count: Int
) {
    guard let userdata, let bytes, count > 0 else { return }
    let box = Unmanaged<MuxPaneCallbackBox>.fromOpaque(userdata).takeUnretainedValue()
    box.pane?.handleTerminalWritePty(Data(bytes: bytes, count: count))
}

nonisolated private func muxPaneSize(
    _ terminal: GhosttyTerminal?,
    _ userdata: UnsafeMutableRawPointer?,
    _ output: UnsafeMutablePointer<GhosttySizeReportSize>?
) -> Bool {
    guard let userdata, let output else { return false }
    let box = Unmanaged<MuxPaneCallbackBox>.fromOpaque(userdata).takeUnretainedValue()
    guard let pane = box.pane else { return false }
    output.pointee = GhosttySizeReportSize(
        rows: pane.size.rows,
        columns: pane.size.columns,
        cell_width: UInt32(pane.size.cellWidthPixels),
        cell_height: UInt32(pane.size.cellHeightPixels)
    )
    return true
}

nonisolated private func muxPaneColorScheme(
    _ terminal: GhosttyTerminal?,
    _ userdata: UnsafeMutableRawPointer?,
    _ output: UnsafeMutablePointer<GhosttyColorScheme>?
) -> Bool {
    guard let output else { return false }
    output.pointee = GHOSTTY_COLOR_SCHEME_DARK
    return true
}

nonisolated private func muxPaneDeviceAttributes(
    _ terminal: GhosttyTerminal?,
    _ userdata: UnsafeMutableRawPointer?,
    _ output: UnsafeMutablePointer<GhosttyDeviceAttributes>?
) -> Bool {
    guard let output else { return false }
    output.pointee.primary.conformance_level = 62
    withUnsafeMutablePointer(to: &output.pointee.primary.features) {
        $0.withMemoryRebound(to: UInt16.self, capacity: 64) {
            $0[0] = 22
            $0[1] = 52
        }
    }
    output.pointee.primary.num_features = 2
    output.pointee.secondary.device_type = 1
    output.pointee.secondary.firmware_version = 10
    output.pointee.secondary.rom_cartridge = 0
    output.pointee.tertiary.unit_id = 0
    return true
}

nonisolated private func muxPaneXtversion(
    _ terminal: GhosttyTerminal?,
    _ userdata: UnsafeMutableRawPointer?
) -> GhosttyString {
    GhosttyString()
}

nonisolated private func muxPaneProgress(
    _ terminal: GhosttyTerminal?,
    _ userdata: UnsafeMutableRawPointer?,
    _ report: UnsafePointer<GhosttyTerminalProgressReport>?
) {
    guard let userdata, let report else { return }
    let box = Unmanaged<MuxPaneCallbackBox>.fromOpaque(userdata).takeUnretainedValue()
    box.pane?.handleProgress(report.pointee)
}

nonisolated private func muxPaneProgramStatus(
    _ terminal: GhosttyTerminal?,
    _ userdata: UnsafeMutableRawPointer?,
    _ report: UnsafePointer<GhosttyTerminalProgramStatus>?
) {
    guard let userdata, let report else { return }
    let box = Unmanaged<MuxPaneCallbackBox>.fromOpaque(userdata).takeUnretainedValue()
    box.pane?.handleProgramStatus(report.pointee)
}

nonisolated private func muxPaneTitleChanged(
    _ terminal: GhosttyTerminal?,
    _ userdata: UnsafeMutableRawPointer?
) {
    guard let userdata else { return }
    let box = Unmanaged<MuxPaneCallbackBox>.fromOpaque(userdata).takeUnretainedValue()
    box.pane?.handleTitleChanged()
}

nonisolated private func muxPanePwdChanged(
    _ terminal: GhosttyTerminal?,
    _ userdata: UnsafeMutableRawPointer?
) {
    guard let userdata else { return }
    let box = Unmanaged<MuxPaneCallbackBox>.fromOpaque(userdata).takeUnretainedValue()
    box.pane?.refreshRetainedStrings()
}

nonisolated private func muxPaneUserVar(
    _ terminal: GhosttyTerminal?,
    _ userdata: UnsafeMutableRawPointer?,
    _ payload: GhosttyString
) {
    guard let userdata else { return }
    let box = Unmanaged<MuxPaneCallbackBox>.fromOpaque(userdata).takeUnretainedValue()
    box.pane?.handleUserVar(copiedString(payload))
}

nonisolated private func muxPaneUnknownSequence(
    _ terminal: GhosttyTerminal?,
    _ userdata: UnsafeMutableRawPointer?,
    _ sequence: UnsafePointer<GhosttyTerminalUnknownSequence>?
) {
    guard let userdata, let sequence,
          sequence.pointee.tag == GHOSTTY_TERMINAL_UNKNOWN_SEQUENCE_APC else { return }
    let apc = sequence.pointee.value.apc
    guard !apc.truncated, apc.content.len > 0, let ptr = apc.content.ptr else { return }
    let box = Unmanaged<MuxPaneCallbackBox>.fromOpaque(userdata).takeUnretainedValue()
    box.pane?.handleTspPayload(Data(bytes: ptr, count: apc.content.len))
}

nonisolated private func muxPaneReset(
    _ terminal: GhosttyTerminal?,
    _ userdata: UnsafeMutableRawPointer?
) {
    guard let userdata else { return }
    let box = Unmanaged<MuxPaneCallbackBox>.fromOpaque(userdata).takeUnretainedValue()
    box.pane?.handleTerminalReset()
}

nonisolated private func muxPaneSemanticPrompt(
    _ terminal: GhosttyTerminal?,
    _ userdata: UnsafeMutableRawPointer?,
    _ event: UnsafePointer<GhosttyTerminalSemanticPrompt>?
) {
    guard let userdata, let event else { return }
    let box = Unmanaged<MuxPaneCallbackBox>.fromOpaque(userdata).takeUnretainedValue()
    switch event.pointee.kind {
    case GHOSTTY_SEMANTIC_PROMPT_PROMPT_START:
        if event.pointee.prompt_kind == GHOSTTY_SEMANTIC_PROMPT_PROMPT_PRIMARY {
            box.pane?.handlePromptStart()
        }
    case GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START, GHOSTTY_SEMANTIC_PROMPT_COMMAND_END:
        box.pane?.handlePromptEnded()
    default:
        break
    }
}

nonisolated private func copiedString(_ value: GhosttyString) -> String {
    guard value.len > 0, let pointer = value.ptr else { return "" }
    return String(decoding: UnsafeBufferPointer(start: pointer, count: value.len), as: UTF8.self)
}

nonisolated private func muxPaneClipboardWrite(
    _ terminal: GhosttyTerminal?,
    _ userdata: UnsafeMutableRawPointer?,
    _ write: UnsafePointer<GhosttyDeferredClipboardWrite>?
) {
    guard let userdata, let write else { return }
    let box = Unmanaged<MuxPaneCallbackBox>.fromOpaque(userdata).takeUnretainedValue()
    box.pane?.handleClipboardWrite(write.pointee)
}

nonisolated private func muxPaneClipboardRead(
    _ terminal: GhosttyTerminal?,
    _ userdata: UnsafeMutableRawPointer?,
    _ read: UnsafePointer<GhosttyDeferredClipboardRead>?
) {
    guard let userdata, let read else { return }
    let box = Unmanaged<MuxPaneCallbackBox>.fromOpaque(userdata).takeUnretainedValue()
    box.pane?.handleClipboardRead(read.pointee)
}

nonisolated private func muxPaneDesktopNotification(
    _ terminal: GhosttyTerminal?,
    _ userdata: UnsafeMutableRawPointer?,
    _ notification: UnsafePointer<GhosttyTerminalDesktopNotification>?
) {
    guard let userdata, let notification else { return }
    let box = Unmanaged<MuxPaneCallbackBox>.fromOpaque(userdata).takeUnretainedValue()
    box.pane?.handleDesktopNotification(
        title: copiedString(notification.pointee.title),
        body: copiedString(notification.pointee.body)
    )
}

nonisolated final class MuxPane: @unchecked Sendable {
    enum PaneError: LocalizedError {
        case spawn(Int32)
        case terminal(GhosttyResult)
        case exec(stage: Int32, error: Int32)
        case checkpoint(GhosttyResult)
        case screenTooLarge

        var errorDescription: String? {
            switch self {
            case .spawn(let error): "could not start process: \(String(cString: strerror(error)))"
            case .terminal(let result): "could not create terminal state (\(String(describing: result)))"
            case .exec(let stage, let error): "process setup failed at stage \(stage): \(String(cString: strerror(error)))"
            case .checkpoint(let result): "could not capture terminal state (\(String(describing: result)))"
            case .screenTooLarge: "screen output exceeds \(MuxLimits.screenReadBytes) byte limit"
            }
        }
    }

    let id: MuxPaneID
    /// User-requested keep-open setting (visible in `cterm ls` and `paneExit`).
    let keepOpen: Bool
    /// Daemon-internal retention for ephemeral control panes so an attached GUI
    /// viewer does not destroy the pane before the CLI finishes reading and retires it.
    let retainAfterExit: Bool
    var shouldRetainInViewerOnExit: Bool { keepOpen || retainAfterExit }
    private(set) var size: MuxPaneSize
    private(set) var childPID: pid_t
    private(set) var exitedStatus: Int32?
    private(set) var metadata: MuxProcessMetadata
    private(set) var retainedTitle = ""
    private(set) var retainedPWD = ""
    private(set) var atPrompt = false
    private(set) var awaitingOutputAfterInput = false
    private(set) var outputSequence: UInt64 = 0
    private(set) var lastOutputUptimeNs: UInt64
    private(set) var prePublishOverflowed = false
    private var pendingEchoBytes = Data()
    private var pendingEchoOffset = 0
    private var expectOptionalEchoLF = false
    /// Remaining expected bytes for a multi-byte canonical echo expansion (e.g. `^C` or `\b \b`).
    private var pendingEchoExpansion = Data()
    private var pendingEchoExpansionOffset = 0
    private var retainedProgress = ""
    private var retainedProgramStatuses: [String: String] = [:]
    /// Latest OSC 1337 SetUserVar per key (e.g. omp's `omp_session_file`), replayed into
    /// checkpoints so a reattached mirror keeps state the program reports only once.
    private var retainedUserVars: [String: String] = [:]
    private(set) var ompSessionFile: String?
    private var titleOwnerPID: pid_t?

    private let queue: DispatchQueue
    private let terminal: GhosttyTerminal
    private let masterFD: Int32
    private let statusFD: Int32
    private let callbackBox: MuxPaneCallbackBox
    private let capturePrePublish: Bool
    private var prePublishBuffer = Data()
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var statusSource: DispatchSourceRead?
    #if canImport(Darwin)
    private var processSource: DispatchSourceProcess?
    #endif
    private var processPollTimer: DispatchSourceTimer?
    private var reapTimer: DispatchSourceTimer?
    private var reapKeepAlive: MuxPane?
    private var reportExitWhenReaped = false
    private var pendingWrites = MuxWriteQueue()
    private var statusBytes = Data()
    private(set) var published = false
    private var closed = false
    private var awaitingContinuationResync = false
    private var clipboardResponseBytes: [UUID: [Int: Data]] = [:]
    private var completingClipboardRead = false
    private var _pendingClipboardRequests: [UUID: MuxClipboardRequest] = [:]
    private var tspSession: TspSession!

    var onDisplay: (@Sendable (MuxPaneID, Data) -> Void)?
    var onPtyOutput: (@Sendable (MuxPaneID, Data) -> Void)?
    var onPromptStart: (@Sendable (MuxPaneID) -> Void)?
    var onNonEchoOutput: (@Sendable (MuxPaneID, UInt64) -> Void)?
    var onTspApplied: (@Sendable (MuxTspApplied) -> Void)?
    var onTspAppliedWithDelivery: (@Sendable (MuxTspApplied, TspAppliedKind) -> Bool)?
    var onClipboardRequest: (@Sendable (MuxClipboardRequest, [Data]) -> Void)?
    var onExit: (@Sendable (MuxPaneID, Int32) -> Void)?
    var onNotification: (@Sendable (MuxPaneID, String, String) -> Void)?
    var onOmpSessionFileChanged: (@Sendable (MuxPaneID, String?) -> Void)?
    var onRetainedCapacityRequest: ((Int, TspReclaimProtection) -> Bool)?
    var onAvailableRetainedBytes: (() -> Int)?
    var onNeedsResync: (@Sendable (MuxPaneID) -> Void)?
    var onReaped: (@Sendable () -> Void)?

    var lastOutputAgeMs: Int {
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsedNs = now >= lastOutputUptimeNs ? (now - lastOutputUptimeNs) : 0
        return Int(min(UInt64(Int.max), elapsedNs / 1_000_000))
    }

    static func stage(
        launch: MuxPaneLaunch,
        inheritedWorkingDirectory: String?,
        programVersion: String,
        muxSocketPath: String? = nil,
        capturePrePublish: Bool = false,
        retainAfterExit: Bool = false,
        queue: DispatchQueue,
        completion: @escaping @Sendable (Result<MuxPane, Error>) -> Void
    ) {
        do {
            let pane = try MuxPane(
                launch: launch,
                inheritedWorkingDirectory: inheritedWorkingDirectory,
                programVersion: programVersion,
                muxSocketPath: muxSocketPath,
                capturePrePublish: capturePrePublish,
                retainAfterExit: retainAfterExit,
                queue: queue
            )
            pane.awaitExec { result in
                switch result {
                case .success: completion(.success(pane))
                case .failure(let error):
                    pane.terminate()
                    completion(.failure(error))
                }
            }
        } catch {
            completion(.failure(error))
        }
    }

    enum InputResult {
        case accepted
        case backpressured
        case closed
    }

    private init(
        launch: MuxPaneLaunch,
        inheritedWorkingDirectory: String?,
        programVersion: String,
        muxSocketPath: String?,
        capturePrePublish: Bool,
        retainAfterExit: Bool,
        queue: DispatchQueue
    ) throws {
        id = launch.paneID
        keepOpen = launch.keepOpen == true
        self.retainAfterExit = retainAfterExit
        size = launch.initialSize
        self.capturePrePublish = capturePrePublish
        self.queue = queue
        self.lastOutputUptimeNs = DispatchTime.now().uptimeNanoseconds
        let effectiveWorkingDirectory = launch.workingDirectory ?? inheritedWorkingDirectory
        metadata = MuxProcessMetadata(
            foregroundPID: nil,
            executableBasename: nil,
            workingDirectory: effectiveWorkingDirectory,
            echoEnabled: true
        )

        var master: Int32 = -1
        var pid: pid_t = -1
        var status: Int32 = -1
        let pixelWidth = UInt16(clamping: Int(launch.initialSize.columns) * Int(launch.initialSize.cellWidthPixels))
        let pixelHeight = UInt16(clamping: Int(launch.initialSize.rows) * Int(launch.initialSize.cellHeightPixels))

        let cwdC = effectiveWorkingDirectory.flatMap { strdup($0) }
        let versionC = strdup(programVersion)
        let forkSocketC = launch.forkSocketPath.flatMap { strdup($0) }
        let paneIDC = strdup(launch.paneID.rawValue.uuidString)
        let muxSocketC = muxSocketPath.flatMap { strdup($0) }
        let shellCmdC = launch.shellCommand.flatMap { strdup($0) }
        var argvOwned: [UnsafeMutablePointer<CChar>?] = []
        if let command = launch.command {
            argvOwned = command.map { strdup($0) }
            argvOwned.append(nil)
        }
        var envOwned: [UnsafeMutablePointer<CChar>?] = []
        if let env = launch.environment, !env.isEmpty {
            for key in env.keys.sorted() {
                envOwned.append(strdup("\(key)=\(env[key]!)"))
            }
            envOwned.append(nil)
        }
        defer {
            free(cwdC)
            free(versionC)
            free(forkSocketC)
            free(paneIDC)
            free(muxSocketC)
            free(shellCmdC)
            for p in argvOwned { free(p) }
            for p in envOwned { free(p) }
        }

        let spawnResult: Int32 = argvOwned.withUnsafeBufferPointer { argvBuf in
            envOwned.withUnsafeBufferPointer { envBuf in
                let argvPtr: UnsafePointer<UnsafePointer<CChar>?>? = launch.command == nil
                    ? nil
                    : argvBuf.baseAddress.map { UnsafeRawPointer($0).assumingMemoryBound(to: UnsafePointer<CChar>?.self) }
                let envPtr: UnsafePointer<UnsafePointer<CChar>?>? = envOwned.isEmpty
                    ? nil
                    : envBuf.baseAddress.map { UnsafeRawPointer($0).assumingMemoryBound(to: UnsafePointer<CChar>?.self) }
                var opts = cterm_pty_spawn_options(
                    rows: launch.initialSize.rows,
                    columns: launch.initialSize.columns,
                    pixel_width: pixelWidth,
                    pixel_height: pixelHeight,
                    working_directory: cwdC,
                    strict_working_directory: launch.workingDirectory != nil,
                    program_version: versionC,
                    fork_socket_path: forkSocketC,
                    pane_number: UInt32(clamping: launch.paneID.ompPaneNumber),
                    pane_id: paneIDC,
                    mux_socket_path: muxSocketC,
                    command_argv: argvPtr,
                    shell_command: shellCmdC,
                    extra_env: envPtr
                )
                return cterm_pty_spawn(&opts, &master, &pid, &status)
            }
        }
        guard spawnResult == 0 else { throw PaneError.spawn(spawnResult) }
        masterFD = master
        childPID = pid
        statusFD = status

        var created: GhosttyTerminal?
        let terminalResult = ghostty_terminal_new(nil, &created, launch.initialSize.columns, launch.initialSize.rows)
        guard terminalResult == GHOSTTY_SUCCESS, let created else {
            close(master); close(status); _ = cterm_pty_terminate(pid)
            throw PaneError.terminal(terminalResult)
        }
        terminal = created
        callbackBox = MuxPaneCallbackBox()
        callbackBox.pane = self
        configureTerminal()

        tspSession = TspSession(role: .authoritative) { [weak self] data in
            self?.enqueuePtyWrite(data)
        }
        tspSession.onAppliedUpdateWithDelivery = { [weak self] update in
            guard let self, published else { return false }
            let applied = Self.muxTspApplied(update, paneID: id)
            if let deliver = onTspAppliedWithDelivery {
                return deliver(applied, update.kind)
            }
            onTspApplied?(applied)
            return true
        }
        tspSession.requestRetainedCapacity = { [weak self] bytes, protection in
            self?.onRetainedCapacityRequest?(bytes, protection) ?? false
        }
        tspSession.availableRetainedBytes = { [weak self] in
            self?.onAvailableRetainedBytes?() ?? 0
        }
        tspSession.updateGeometry(
            cols: Int(size.columns),
            cellW: size.cellWidthPoints,
            cellH: size.cellHeightPoints
        )
        armPTYRead()
    }

    deinit {
        closeResources(terminate: true)
        ghostty_terminal_free(terminal)
    }

    private func configureTerminal() {
        let userdata = Unmanaged.passUnretained(callbackBox).toOpaque()
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_USERDATA, userdata)
        setCallback(GHOSTTY_TERMINAL_OPT_WRITE_PTY, muxPaneWritePty as GhosttyTerminalWritePtyFn)
        setCallback(GHOSTTY_TERMINAL_OPT_TITLE_CHANGED, muxPaneTitleChanged as GhosttyTerminalTitleChangedFn)
        setCallback(GHOSTTY_TERMINAL_OPT_PWD_CHANGED, muxPanePwdChanged as GhosttyTerminalPwdChangedFn)
        setCallback(GHOSTTY_TERMINAL_OPT_UNKNOWN_SEQUENCE, muxPaneUnknownSequence as GhosttyTerminalUnknownSequenceFn)
        setCallback(GHOSTTY_TERMINAL_OPT_RESET, muxPaneReset as GhosttyTerminalResetFn)
        setCallback(GHOSTTY_TERMINAL_OPT_USER_VAR, muxPaneUserVar as GhosttyTerminalUserVarFn)
        setCallback(
            GHOSTTY_TERMINAL_OPT_SEMANTIC_PROMPT,
            muxPaneSemanticPrompt as GhosttyTerminalSemanticPromptFn
        )
        setCallback(
            GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE_DEFERRED,
            muxPaneClipboardWrite as GhosttyTerminalDeferredClipboardWriteFn
        )
        setCallback(
            GHOSTTY_TERMINAL_OPT_CLIPBOARD_READ_DEFERRED,
            muxPaneClipboardRead as GhosttyTerminalDeferredClipboardReadFn
        )
        setCallback(
            GHOSTTY_TERMINAL_OPT_DESKTOP_NOTIFICATION,
            muxPaneDesktopNotification as GhosttyTerminalDesktopNotificationFn
        )
        setCallback(GHOSTTY_TERMINAL_OPT_SIZE, muxPaneSize as GhosttyTerminalSizeFn)
        setCallback(GHOSTTY_TERMINAL_OPT_COLOR_SCHEME, muxPaneColorScheme as GhosttyTerminalColorSchemeFn)
        setCallback(
            GHOSTTY_TERMINAL_OPT_DEVICE_ATTRIBUTES,
            muxPaneDeviceAttributes as GhosttyTerminalDeviceAttributesFn
        )
        setCallback(GHOSTTY_TERMINAL_OPT_XTVERSION, muxPaneXtversion as GhosttyTerminalXtversionFn)
        setCallback(GHOSTTY_TERMINAL_OPT_PROGRESS_REPORT, muxPaneProgress as GhosttyTerminalProgressReportFn)
        setCallback(
            GHOSTTY_TERMINAL_OPT_PROGRAM_STATUS,
            muxPaneProgramStatus as GhosttyTerminalProgramStatusFn
        )
        var unknownLimit = 262_144
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_UNKNOWN_MAX_BYTES, &unknownLimit)
        var continuationLimit = MuxLimits.dataChunkBytes
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_CONTINUATION_MAX_BYTES, &continuationLimit)
        var scrollbackLimit = MuxLimits.retainedBytes
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &scrollbackLimit)

        var foreground = GhosttyColorRgb(r: MuxTerminalProfile.foreground.red, g: MuxTerminalProfile.foreground.green, b: MuxTerminalProfile.foreground.blue)
        var background = GhosttyColorRgb(r: MuxTerminalProfile.background.red, g: MuxTerminalProfile.background.green, b: MuxTerminalProfile.background.blue)
        var cursor = GhosttyColorRgb(r: MuxTerminalProfile.cursor.red, g: MuxTerminalProfile.cursor.green, b: MuxTerminalProfile.cursor.blue)
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &foreground)
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &background)
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, &cursor)
        var palette = [GhosttyColorRgb](repeating: .init(), count: 256)
        if ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_COLOR_PALETTE_DEFAULT, &palette) == GHOSTTY_SUCCESS {
            for (index, color) in MuxTerminalProfile.palette.enumerated() {
                palette[index] = .init(r: color.red, g: color.green, b: color.blue)
            }
            _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, &palette)
        }
    }

    private func setCallback<T>(_ option: GhosttyTerminalOption, _ callback: T) {
        let pointer = unsafeBitCast(callback, to: UnsafeRawPointer.self)
        _ = ghostty_terminal_set(terminal, option, pointer)
    }

    private func awaitExec(_ completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        let source = DispatchSource.makeReadSource(fileDescriptor: statusFD, queue: queue)
        statusSource = source
        source.setEventHandler { [weak self] in
            guard let self else { return }
            var buffer = [UInt8](repeating: 0, count: MemoryLayout<cterm_spawn_error>.size)
            while true {
                let count = read(self.statusFD, &buffer, buffer.count)
                if count > 0 {
                    self.statusBytes.append(buffer, count: count)
                    continue
                }
                if count == 0 {
                    source.cancel()
                    self.statusSource = nil
                    if self.statusBytes.count >= MemoryLayout<cterm_spawn_error>.size {
                        let failure = self.statusBytes.withUnsafeBytes { $0.loadUnaligned(as: cterm_spawn_error.self) }
                        completion(.failure(PaneError.exec(stage: failure.stage, error: failure.error)))
                    } else {
                        completion(.success(()))
                    }
                    return
                }
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
                if errno == EINTR { continue }
                source.cancel()
                self.statusSource = nil
                completion(.failure(PaneError.exec(stage: 0, error: errno)))
                return
            }
        }
        source.setCancelHandler { [statusFD] in close(statusFD) }
        source.resume()
    }

    func publish(
        replayPrePublishTo: ((Data) -> Void)? = nil,
        onPublishComplete: (() -> Void)? = nil
    ) {
        published = true
        if !prePublishBuffer.isEmpty {
            let buffered = prePublishBuffer
            prePublishBuffer.removeAll(keepingCapacity: false)
            replayPrePublishTo?(buffered)
        }
        onPublishComplete?()
        if let status = exitedStatus, reportExitWhenReaped {
            onExit?(id, status)
        }
        refreshProcessMetadata()
    }

    private func armPTYRead() {
        let source = DispatchSource.makeReadSource(fileDescriptor: masterFD, queue: queue)
        readSource = source
        source.setEventHandler { [weak self] in self?.readReady() }
        source.setCancelHandler { [masterFD] in close(masterFD) }
        source.resume()
    }

    private func readReady() {
        guard !closed else { return }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var budget = 4
        while budget > 0 {
            budget -= 1
            let count = read(masterFD, &buffer, buffer.count)
            if count > 0 {
                let data = Data(buffer.prefix(count))
                let nonEchoBytes = consumeKernelEchoPrefix(from: data)
                if nonEchoBytes > 0 {
                    outputSequence &+= UInt64(nonEchoBytes)
                    lastOutputUptimeNs = DispatchTime.now().uptimeNanoseconds
                    awaitingOutputAfterInput = false
                }
                if published {
                    onPtyOutput?(id, data)
                    if nonEchoBytes > 0 {
                        onNonEchoOutput?(id, outputSequence)
                    }
                } else if capturePrePublish, !prePublishOverflowed {
                    if data.count <= MuxLimits.serverQueueBytes - prePublishBuffer.count {
                        prePublishBuffer.append(data)
                    } else {
                        prePublishOverflowed = true
                        prePublishBuffer.removeAll(keepingCapacity: false)
                    }
                }
                if awaitingContinuationResync {
                    var stop = GhosttyTerminalWriteStop()
                    stop.size = MemoryLayout<GhosttyTerminalWriteStop>.size
                    let result = data.withUnsafeBytes { raw in
                        ghostty_terminal_vt_write_until(
                            terminal,
                            raw.bindMemory(to: UInt8.self).baseAddress,
                            raw.count,
                            UInt32(GHOSTTY_TERMINAL_BOUNDARY_GROUND.rawValue),
                            &stop
                        )
                    }
                    if result == GHOSTTY_SUCCESS {
                        awaitingContinuationResync = false
                        onNeedsResync?(id)
                        let consumed = min(data.count, stop.consumed)
                        if consumed < data.count {
                            let remainder = data.subdata(in: consumed..<data.count)
                            remainder.withUnsafeBytes { raw in
                                ghostty_terminal_vt_write(
                                    terminal, raw.bindMemory(to: UInt8.self).baseAddress, raw.count
                                )
                            }
                            if published { onDisplay?(id, remainder) }
                        }
                    }
                    continue
                }
                data.withUnsafeBytes { raw in
                    ghostty_terminal_vt_write(
                        terminal, raw.bindMemory(to: UInt8.self).baseAddress, raw.count
                    )
                }
                if published { onDisplay?(id, data) }
                continue
            }
            if count == 0 || (count < 0 && errno == EIO) {
                finishExit()
                return
            }
            if errno == EAGAIN || errno == EWOULDBLOCK { return }
            if errno == EINTR { continue }
            finishExit()
            return
        }
    }

    func handleTerminalWritePty(_ data: Data) {
        enqueuePtyWrite(data, queued: completingClipboardRead)
    }

    @discardableResult
    func enqueuePtyWrite(
        _ data: Data,
        source: MuxPaneWriteSource = .terminalReply,
        queued: Bool = false,
        priority: Bool = false,
        tracksEcho: Bool = false
    ) -> Bool {
        guard !closed, !data.isEmpty else { return false }
        if !queued && !MuxPaneWriteAdmission.accepts(
            pendingBytes: pendingWrites.boundedBytes,
            incomingBytes: data.count,
            source: source
        ) {
            if source == .terminalReply { terminate(reportExit: true) }
            return false
        }

        pendingWrites.enqueue(data, priority: priority, bounded: !queued, tracksEcho: tracksEcho)
        if writeSource == nil {
            let source = DispatchSource.makeWriteSource(fileDescriptor: masterFD, queue: queue)
            writeSource = source
            source.setEventHandler { [weak self] in self?.writeReady() }
            source.resume()
        }
        return true
    }

    private func writeReady() {
        guard !pendingWrites.isEmpty else {
            writeSource?.cancel(); writeSource = nil
            return
        }
        let count = pendingWrites.writeNext(preservePartialFrame: false) { data, tracksEcho in
            let count = data.withUnsafeBytes { raw in write(masterFD, raw.baseAddress, raw.count) }
            if tracksEcho, count > 0 {
                recordInputEcho(data.prefix(count))
            }
            return count
        }
        if count < 0, errno != EAGAIN, errno != EWOULDBLOCK, errno != EINTR {
            terminate(reportExit: true)
        }
        if pendingWrites.isEmpty {
            writeSource?.cancel(); writeSource = nil
        }
    }

    private func resetPendingEcho() {
        pendingEchoBytes.removeAll(keepingCapacity: false)
        pendingEchoOffset = 0
        expectOptionalEchoLF = false
        pendingEchoExpansion.removeAll(keepingCapacity: false)
        pendingEchoExpansionOffset = 0
    }

    private func consumeKernelEchoPrefix(from chunk: Data) -> Int {
        guard !pendingEchoBytes.isEmpty || expectOptionalEchoLF || pendingEchoExpansionOffset < pendingEchoExpansion.count else {
            return chunk.count
        }
        var i = 0
        while i < chunk.count {
            let actual = chunk[chunk.startIndex + i]
            if pendingEchoExpansionOffset < pendingEchoExpansion.count {
                let exp = pendingEchoExpansion[pendingEchoExpansion.startIndex + pendingEchoExpansionOffset]
                if actual == exp {
                    i += 1
                    pendingEchoExpansionOffset += 1
                    if pendingEchoExpansionOffset >= pendingEchoExpansion.count {
                        pendingEchoExpansion.removeAll(keepingCapacity: false)
                        pendingEchoExpansionOffset = 0
                    }
                    continue
                } else {
                    resetPendingEcho()
                    break
                }
            }
            if expectOptionalEchoLF {
                expectOptionalEchoLF = false
                if actual == 0x0A {
                    i += 1
                    continue
                }
            }
            guard pendingEchoOffset < pendingEchoBytes.count else { break }
            let expected = pendingEchoBytes[pendingEchoBytes.startIndex + pendingEchoOffset]
            if (expected == 0x7F || expected == 0x08) && actual == 0x08 {
                // Canonical ECHOE erases with `\b \b` (0x08 0x20 0x08).
                i += 1
                pendingEchoOffset += 1
                pendingEchoExpansion = Data([0x20, 0x08])
                pendingEchoExpansionOffset = 0
            } else if expected == 0x7F && actual == 0x5E {
                // ECHOCTL renders DEL as `^?`.
                i += 1
                pendingEchoOffset += 1
                pendingEchoExpansion = Data([0x3F])
                pendingEchoExpansionOffset = 0
            } else if expected < 0x20 && expected != 0x09 && expected != 0x0A && expected != 0x0D && actual == 0x5E {
                // ECHOCTL renders control bytes 0x01..0x1F as `^@`..`^_`.
                i += 1
                pendingEchoOffset += 1
                pendingEchoExpansion = Data([expected &+ 0x40])
                pendingEchoExpansionOffset = 0
            } else if expected == 0x7F || expected == 0x08 {
                // Canonical erase on an empty line emits no echo bytes; skip and match `actual`
                // against the next expected input byte.
                pendingEchoOffset += 1
                continue
            } else if actual == expected {
                i += 1
                pendingEchoOffset += 1
                if expected == 0x0D {
                    expectOptionalEchoLF = true
                }
            } else if expected == 0x0D && actual == 0x0A {
                i += 1
                pendingEchoOffset += 1
            } else if expected == 0x0A && actual == 0x0D {
                // ONLCR translates echoed LF (0x0A) into CRLF (0x0D 0x0A).
                i += 1
                pendingEchoOffset += 1
                pendingEchoExpansion = Data([0x0A])
                pendingEchoExpansionOffset = 0
            } else {
                resetPendingEcho()
                break
            }
        }
        if pendingEchoOffset >= pendingEchoBytes.count {
            pendingEchoBytes.removeAll(keepingCapacity: false)
            pendingEchoOffset = 0
        }
        return chunk.count - i
    }

    func input(_ data: Data, queued: Bool = false) -> InputResult {
        guard !closed else { return .closed }
        guard !data.isEmpty else { return .accepted }
        guard enqueuePtyWrite(data, source: .input, queued: queued, tracksEcho: true) else {
            return .backpressured
        }
        atPrompt = false
        awaitingOutputAfterInput = true
        return .accepted
    }

    func interrupt(_ data: Data) {
        guard enqueuePtyWrite(data, source: .input, queued: true, priority: true, tracksEcho: true) else { return }
        atPrompt = false
        awaitingOutputAfterInput = true
        writeReady()
    }

    private func recordInputEcho(_ data: Data) {
        var echoEnabled = false
        if cterm_pty_echo_enabled(masterFD, &echoEnabled) == 0, echoEnabled {
            if pendingEchoOffset > 0 {
                pendingEchoBytes.removeFirst(pendingEchoOffset)
                pendingEchoOffset = 0
            }
            if pendingEchoBytes.count + data.count <= 65_536 {
                pendingEchoBytes.append(data)
                return
            }
        }
        resetPendingEcho()
    }

    func readScreen(
        format: MuxScreenFormat,
        scrollback: Bool,
        lines: Int?
    ) throws -> (data: Data, rows: UInt16, columns: UInt16, scrollbackRows: Int) {
        var rawScrollbackRows: UInt = 0
        _ = ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &rawScrollbackRows)
        let scrollbackRows = Int(clamping: rawScrollbackRows)

        let rows = Int(size.rows)
        let cols = Int(size.columns)
        guard rows > 0, cols > 0 else {
            return (Data(), size.rows, size.columns, scrollbackRows)
        }
        if let lines, lines <= 0 {
            return (Data(), size.rows, size.columns, scrollbackRows)
        }

        var options = GhosttyFormatterTerminalOptions()
        options.size = MemoryLayout<GhosttyFormatterTerminalOptions>.size
        options.emit = format == .vt ? GHOSTTY_FORMATTER_FORMAT_VT : GHOSTTY_FORMATTER_FORMAT_PLAIN
        options.unwrap = false
        options.trim = format == .plain
        options.extra.size = MemoryLayout<GhosttyFormatterTerminalExtra>.size
        options.extra.screen.size = MemoryLayout<GhosttyFormatterScreenExtra>.size
        if format == .vt {
            options.extra.screen.cursor = true
            options.extra.screen.style = true
        }

        func makePoint(tag: GhosttyPointTag, x: UInt16, y: UInt32) -> GhosttyPoint {
            var point = GhosttyPoint()
            point.tag = tag
            point.value.coordinate = GhosttyPointCoordinate(x: x, y: y)
            return point
        }

        func formatWithOptions(_ opts: GhosttyFormatterTerminalOptions) throws -> Data {
            var formatter: GhosttyFormatter?
            let createResult = ghostty_formatter_terminal_new(nil, &formatter, terminal, opts)
            guard createResult == GHOSTTY_SUCCESS, let formatter else {
                throw PaneError.checkpoint(createResult)
            }
            defer { ghostty_formatter_free(formatter) }
            let buffer = MuxBoundedBuffer(limit: MuxLimits.screenReadBytes)
            let writer = GhosttyWriter(
                write: muxBoundedBufferWrite,
                userdata: Unmanaged.passUnretained(buffer).toOpaque()
            )
            let formatResult = ghostty_formatter_format(formatter, writer)
            if buffer.overflowed {
                throw PaneError.screenTooLarge
            }
            guard formatResult == GHOSTTY_SUCCESS else {
                throw PaneError.checkpoint(formatResult)
            }
            return buffer.data
        }

        let formatted: Data
        if scrollback && lines == nil {
            options.selection = nil
            formatted = try formatWithOptions(options)
        } else {
            let startPoint: GhosttyPoint
            let endPoint: GhosttyPoint
            if scrollback, let n = lines {
                let totalRows = scrollbackRows + rows
                let startY = max(0, totalRows - n)
                startPoint = makePoint(tag: GHOSTTY_POINT_TAG_SCREEN, x: 0, y: UInt32(clamping: startY))
                endPoint = makePoint(tag: GHOSTTY_POINT_TAG_SCREEN, x: UInt16(cols - 1), y: UInt32(clamping: totalRows - 1))
            } else if let n = lines {
                let startY = max(0, rows - n)
                startPoint = makePoint(tag: GHOSTTY_POINT_TAG_ACTIVE, x: 0, y: UInt32(clamping: startY))
                endPoint = makePoint(tag: GHOSTTY_POINT_TAG_ACTIVE, x: UInt16(cols - 1), y: UInt32(clamping: rows - 1))
            } else {
                startPoint = makePoint(tag: GHOSTTY_POINT_TAG_ACTIVE, x: 0, y: 0)
                endPoint = makePoint(tag: GHOSTTY_POINT_TAG_ACTIVE, x: UInt16(cols - 1), y: UInt32(clamping: rows - 1))
            }

            var startRef = GhosttyGridRef()
            startRef.size = MemoryLayout<GhosttyGridRef>.size
            var endRef = GhosttyGridRef()
            endRef.size = MemoryLayout<GhosttyGridRef>.size
            let startOk = ghostty_terminal_grid_ref(terminal, startPoint, &startRef) == GHOSTTY_SUCCESS
            let endOk = ghostty_terminal_grid_ref(terminal, endPoint, &endRef) == GHOSTTY_SUCCESS
            if startOk && endOk {
                var selection = GhosttySelection()
                selection.size = MemoryLayout<GhosttySelection>.size
                selection.start = startRef
                selection.end = endRef
                selection.rectangle = false
                formatted = try withUnsafePointer(to: selection) { selPtr in
                    var opts = options
                    opts.selection = selPtr
                    return try formatWithOptions(opts)
                }
            } else {
                options.selection = nil
                formatted = try formatWithOptions(options)
            }
        }

        let sliced = lines.map { Self.tailLines(formatted, count: $0) } ?? formatted
        return (sliced, size.rows, size.columns, scrollbackRows)
    }

    private static func tailLines(_ data: Data, count limit: Int) -> Data {
        guard limit > 0, !data.isEmpty else { return Data() }
        let newline: UInt8 = 0x0A
        var endIndex = data.endIndex
        if data[data.index(before: endIndex)] == newline {
            endIndex = data.index(before: endIndex)
        }
        var newlinesFound = 0
        var idx = endIndex
        while idx > data.startIndex {
            idx = data.index(before: idx)
            if data[idx] == newline {
                newlinesFound += 1
                if newlinesFound == limit {
                    return Data(data[data.index(after: idx)..<data.endIndex])
                }
            }
        }
        return data
    }

    func resize(_ newSize: MuxPaneSize) {
        guard !closed else { return }
        size = newSize
        let width = UInt16(clamping: Int(newSize.columns) * Int(newSize.cellWidthPixels))
        let height = UInt16(clamping: Int(newSize.rows) * Int(newSize.cellHeightPixels))
        _ = cterm_pty_resize(masterFD, newSize.rows, newSize.columns, width, height)
        _ = ghostty_terminal_resize(
            terminal, newSize.columns, newSize.rows,
            UInt32(newSize.cellWidthPixels), UInt32(newSize.cellHeightPixels)
        )
        tspSession.updateGeometry(
            cols: Int(newSize.columns),
            cellW: newSize.cellWidthPoints,
            cellH: newSize.cellHeightPoints
        )
    }

    func setFocus(_ focused: Bool) {
        _ = ghostty_terminal_set_focus(terminal, focused)
    }

    func setVisibility(_ visible: Bool) {
        _ = ghostty_terminal_set_visibility(terminal, visible)
        tspSession.setVisible(visible)
    }

    func clear(_ kind: MuxClearKind) {
        _ = ghostty_terminal_clear_screen(terminal, kind == .history)
    }

    func checkpointSpool() throws -> Int32 {
        var template = Array("/tmp/cterm-mux-checkpoint.XXXXXX".utf8CString)
        let fd = template.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress) }
        guard fd >= 0 else { throw PaneError.checkpoint(GHOSTTY_IO_ERROR) }
        unlink(template)
        _ = fchmod(fd, 0o600)
        _ = fcntl(fd, F_SETFD, fcntl(fd, F_GETFD) | FD_CLOEXEC)
        do {
            var options = GhosttyFormatterTerminalOptions()
            options.size = MemoryLayout<GhosttyFormatterTerminalOptions>.size
            options.emit = GHOSTTY_FORMATTER_FORMAT_VT
            options.unwrap = false
            options.trim = false
            options.extra.size = MemoryLayout<GhosttyFormatterTerminalExtra>.size
            options.extra.palette = true
            options.extra.modes = true
            options.extra.scrolling_region = true
            options.extra.tabstops = true
            options.extra.pwd = true
            options.extra.keyboard = true
            options.extra.screen.size = MemoryLayout<GhosttyFormatterScreenExtra>.size
            options.extra.screen.cursor = true
            options.extra.screen.style = true
            options.extra.screen.hyperlink = true
            options.extra.screen.protection = true
            options.extra.screen.kitty_keyboard = true
            options.extra.screen.charsets = true

            var formatter: GhosttyFormatter?
            let create = ghostty_formatter_terminal_checkpoint_new(nil, &formatter, terminal, options)
            guard create == GHOSTTY_SUCCESS, let formatter else { throw PaneError.checkpoint(create) }
            defer { ghostty_formatter_free(formatter) }
            let spool = MuxCheckpointSpool(fd: fd)
            let writer = GhosttyWriter(
                write: muxCheckpointWrite,
                userdata: Unmanaged.passUnretained(spool).toOpaque()
            )
            let result = ghostty_formatter_format(formatter, writer)
            guard result == GHOSTTY_SUCCESS else { throw PaneError.checkpoint(result) }
            var prefixes = [
                retainedTitle.isEmpty ? "" : "\u{1b}]2;\(retainedTitle)\u{1b}\\",
                retainedPWD.isEmpty ? "" : "\u{1b}]7;\(retainedPWD)\u{1b}\\",
                retainedProgress,
            ]
            prefixes.append(contentsOf: retainedProgramStatuses.values.sorted())
            prefixes.append(contentsOf: retainedUserVars.values.sorted())
            for prefix in prefixes where !prefix.isEmpty {
                guard prefix.utf8.withContiguousStorageIfAvailable({
                    muxCheckpointWrite(
                        Unmanaged.passUnretained(spool).toOpaque(), $0.baseAddress, $0.count
                    )
                }) == true else { throw PaneError.checkpoint(GHOSTTY_IO_ERROR) }
            }
            var continuation: UnsafeMutablePointer<UInt8>?
            var continuationLength = 0
            let continuationResult = ghostty_terminal_continuation_alloc(
                terminal, nil, &continuation, &continuationLength
            )
            if continuationResult == GHOSTTY_SUCCESS {
                if let continuation, continuationLength > 0 {
                    defer { ghostty_free(nil, continuation, continuationLength) }
                    guard muxCheckpointWrite(
                        Unmanaged.passUnretained(spool).toOpaque(),
                        continuation,
                        continuationLength
                    ) else { throw PaneError.checkpoint(GHOSTTY_IO_ERROR) }
                }
            } else {
                awaitingContinuationResync = true
            }
            guard lseek(fd, 0, SEEK_SET) == 0 else {
                throw PaneError.checkpoint(GHOSTTY_IO_ERROR)
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    func refreshRetainedStrings() {
        retainedTitle = terminalString(GHOSTTY_TERMINAL_DATA_TITLE)
        retainedPWD = terminalString(GHOSTTY_TERMINAL_DATA_PWD)
    }


    func handleTitleChanged() {
        retainedTitle = terminalString(GHOSTTY_TERMINAL_DATA_TITLE)
        titleOwnerPID = metadata.foregroundPID
    }
    private func terminalString(_ kind: GhosttyTerminalData) -> String {
        var value = GhosttyString()
        guard ghostty_terminal_get(terminal, kind, &value) == GHOSTTY_SUCCESS,
              value.len > 0, let ptr = value.ptr else { return "" }
        return String(decoding: UnsafeBufferPointer(start: ptr, count: value.len), as: UTF8.self)
    }

    func handleProgress(_ report: GhosttyTerminalProgressReport) {
        retainedProgress = "\u{1b}]9;4;\(report.state.rawValue);\(report.progress)\u{1b}\\"
    }

    func handleProgramStatus(_ report: GhosttyTerminalProgramStatus) {
        let id = copiedString(report.id)
        if report.state == GHOSTTY_PROGRAM_STATUS_STATE_IDLE {
            if id.isEmpty { retainedProgramStatuses.removeAll() }
            else { retainedProgramStatuses.removeValue(forKey: id) }
            return
        }
        var fields = ["state=\(programStatusState(report.state))"]
        if !id.isEmpty { fields.append("id=\(id)") }
        let app = copiedString(report.app)
        if !app.isEmpty { fields.append("app=\(app)") }
        if report.progress >= 0 { fields.append("progress=\(report.progress)") }
        let title = copiedString(report.title)
        if !title.isEmpty { fields.append("title=\(Data(title.utf8).base64EncodedString())") }
        let message = copiedString(report.message)
        if !message.isEmpty { fields.append("msg=\(Data(message.utf8).base64EncodedString())") }
        retainedProgramStatuses[id] = "\u{1b}]7501;\(fields.joined(separator: ":"))\u{1b}\\"
    }

    /// `payload` is `key=base64value`; a bare `key` (or empty value) clears it.
    func handleUserVar(_ payload: String) {
        let parts = payload.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let key = String(parts[0])
        guard !key.isEmpty else { return }
        if parts.count < 2 || parts[1].isEmpty {
            retainedUserVars.removeValue(forKey: key)
            if key == "omp_session_file" {
                updateOmpSessionFile(nil)
            }
        } else {
            retainedUserVars[key] = "\u{1b}]1337;SetUserVar=\(payload)\u{1b}\\"
            if key == "omp_session_file",
               let parsed = OmpUserVar.parse(Data(payload.utf8)) {
                updateOmpSessionFile(parsed.value.isEmpty ? nil : parsed.value)
            }
        }
    }

    private func updateOmpSessionFile(_ next: String?) {
        guard ompSessionFile != next else { return }
        ompSessionFile = next
        onOmpSessionFileChanged?(id, next)
    }

    private func programStatusState(_ state: GhosttyProgramStatusState) -> String {
        switch state {
        case GHOSTTY_PROGRAM_STATUS_STATE_IDLE: "idle"
        case GHOSTTY_PROGRAM_STATUS_STATE_WORKING: "working"
        case GHOSTTY_PROGRAM_STATUS_STATE_DONE: "done"
        case GHOSTTY_PROGRAM_STATUS_STATE_BLOCKED: "blocked"
        case GHOSTTY_PROGRAM_STATUS_STATE_ERROR: "error"
        default: "idle"
        }
    }

    func handleTspPayload(_ payload: Data) {
        tspSession.handleApcPayload(payload)
    }

    func handleTspInteraction(_ interaction: MuxTspInteraction, queued: Bool) {
        tspSession.forwardClientInteraction(
            surfaceID: interaction.surfaceID,
            incarnation: interaction.incarnation,
            payload: interaction.payload,
            deliver: queued ? { [weak self] data in
                _ = self?.enqueuePtyWrite(data, queued: true)
            } : nil
        )
    }

    var hasTspState: Bool {
        tspSession.hasLiveSurface || tspSession.programState != .none
    }

    var tspChatSurfaceInfo: (surfaceID: String, incarnation: UInt64, mainChildIDs: [String])? {
        guard let chat = tspSession.chatSurface else { return nil }
        return (chat.id, chat.incarnation, chat.document.mainChildIDs)
    }

    func tspTopLevelMainChildID(surfaceID: String, incarnation: UInt64, nodeID: String) -> String? {
        guard let chat = tspSession.chatSurface,
              chat.id == surfaceID, chat.incarnation == incarnation else { return nil }
        return chat.document.topLevelMainChildID(of: nodeID)
    }

    func tspLazyRestoreHeader(
        sentBlobIDs: inout Set<String>
    ) -> (updates: [MuxTspApplied], chatSurfaceID: String?, chatIncarnation: UInt64?) {
        let header = tspSession.lazyRestoreHeader(sentBlobIDs: &sentBlobIDs)
        return (header.updates.map { Self.muxTspApplied($0, paneID: id) },
                header.chatSurfaceID, header.chatIncarnation)
    }

    func tspLazyRestoreMainChild(
        surfaceID: String, incarnation: UInt64, childID: String, beforeID: String?,
        sentBlobIDs: inout Set<String>
    ) -> (updates: [MuxTspApplied], encodedBytes: Int)? {
        guard let child = tspSession.lazyRestoreMainChild(
            surfaceID: surfaceID, incarnation: incarnation, childID: childID, beforeID: beforeID,
            sentBlobIDs: &sentBlobIDs
        ) else { return nil }
        return (child.updates.map { Self.muxTspApplied($0, paneID: id) }, child.encodedBytes)
    }

    func tspClientNeedsBlob(_ blobID: String, loadedChatChildIDs: Set<String>) -> Bool {
        tspSession.clientNeedsBlob(blobID, loadedChatChildIDs: loadedChatChildIDs)
    }

    func tspLazyBlobUpdates(
        for blobIDs: Set<String>, sentBlobIDs: inout Set<String>
    ) -> [MuxTspApplied] {
        tspSession.lazyBlobUpdates(for: blobIDs, sentBlobIDs: &sentBlobIDs).map {
            Self.muxTspApplied($0, paneID: id)
        }
    }

    func tspSearchUnloaded(
        surfaceID: String, incarnation: UInt64, childIDs: [String], query: String
    ) -> (total: Int, hits: [MuxTspSearchHit]) {
        guard let chat = tspSession.chatSurface,
              chat.id == surfaceID, chat.incarnation == incarnation else { return (0, []) }
        let result = chat.document.searchMainChildren(childIDs: childIDs, query: query)
        return (result.total, result.hits.map { MuxTspSearchHit(nodeID: $0.nodeID, count: $0.count) })
    }

    func tspRestoreUpdateIterator() -> AnyIterator<MuxTspApplied> {
        let source = tspSession.canonicalRestoreUpdateIterator()
        return AnyIterator { [id] in source.next().map { Self.muxTspApplied($0, paneID: id) } }
    }

    private static func muxTspApplied(_ update: TspAppliedUpdate, paneID: MuxPaneID) -> MuxTspApplied {
        MuxTspApplied(
            paneID: paneID,
            surfaceID: update.surfaceID,
            incarnation: update.incarnation,
            producerSequence: update.producerSequence,
            updateSequence: update.updateSequence,
            offset: 0,
            final: true,
            transient: update.transient,
            payload: update.payload,
            reset: update.reset,
            removedBlobIDs: update.removedBlobIDs,
            lazyHeader: update.lazyHeader ? true : nil
        )
    }

    func tspRendered(_ rendered: MuxTspRendered) {
        tspSession.applyRenderedWatermark(
            surfaceID: rendered.surfaceID,
            incarnation: rendered.incarnation,
            updateSequence: rendered.updateSequence,
            consumedTransients: rendered.consumedTransients
        )
    }

    func handleDesktopNotification(title: String, body: String) {
        guard published else { return }
        onNotification?(id, title, body)
    }

    func handleClipboardWrite(_ value: GhosttyDeferredClipboardWrite) {
        var descriptors: [MuxClipboardContentDescriptor] = []
        var payloads: [Data] = []
        if let contents = value.contents {
            for index in 0..<value.contents_len {
                let item = contents[index]
                let mime = copiedString(item.mime)
                let data = item.data.len == 0 || item.data.ptr == nil
                    ? Data()
                    : Data(bytes: item.data.ptr!, count: item.data.len)
                descriptors.append(.init(mime: mime, byteCount: data.count))
                payloads.append(data)
            }
        }
        let request = MuxClipboardRequest(
            id: UUID(), paneID: id, token: value.token, kind: .write,
            location: MuxClipboardLocation(rawValue: Int32(value.location.rawValue)) ?? .standard,
            name: copiedString(value.name), granted: value.granted,
            canRemember: value.can_remember, mimes: [], list: false, contents: descriptors
        )
        _pendingClipboardRequests[request.id] = request
        guard published, let onClipboardRequest else {
            deferClipboardDenial(request.id)
            return
        }
        onClipboardRequest(request, payloads)
    }

    func handleClipboardRead(_ value: GhosttyDeferredClipboardRead) {
        var mimes: [String] = []
        if let source = value.mimes {
            for index in 0..<value.mimes_len { mimes.append(copiedString(source[index])) }
        }
        let request = MuxClipboardRequest(
            id: UUID(), paneID: id, token: value.token, kind: .read,
            location: MuxClipboardLocation(rawValue: Int32(value.location.rawValue)) ?? .standard,
            name: copiedString(value.name), granted: value.granted,
            canRemember: value.can_remember, mimes: mimes, list: value.list, contents: []
        )
        _pendingClipboardRequests[request.id] = request
        guard published, let onClipboardRequest else {
            deferClipboardDenial(request.id)
            return
        }
        onClipboardRequest(request, [])
    }

    private func deferClipboardDenial(_ requestID: UUID) {
        // libghostty-vt invokes this code from inside its parser callback.
        // Completing on the next owner-queue turn lets that parser frame
        // unwind before the deferred state can be released.
        queue.async { [weak self] in
            self?.completeClipboard(requestID: requestID, response: .init(
                requestID: requestID, result: .denied, contents: [],
                available: [], remember: false
            ))
        }
    }

    func appendClipboardResponse(_ chunk: MuxClipboardChunk) {
        var entries = clipboardResponseBytes[chunk.requestID, default: [:]]
        var data = entries[chunk.contentIndex, default: Data()]
        guard data.count == chunk.offset,
              data.count <= MuxLimits.tspMessageBytes - min(MuxLimits.tspMessageBytes, chunk.data.count)
        else { return }
        data.append(chunk.data)
        entries[chunk.contentIndex] = data
        clipboardResponseBytes[chunk.requestID] = entries
    }

    func completeClipboard(requestID: UUID, response: MuxClipboardResponse) {
        let payloads = clipboardResponseBytes.removeValue(forKey: requestID) ?? [:]
        guard let pending = pendingClipboardRequest(requestID) else { return }
        if pending.kind == .write {
            var reply = GhosttyClipboardWriteReply(
                size: MemoryLayout<GhosttyClipboardWriteReply>.size,
                result: clipboardWriteResult(response.result),
                remember: response.remember
            )
            _ = ghostty_terminal_clipboard_write_complete(terminal, pending.token, &reply)
            return
        }
        var values: [(String, Data)] = []
        values.reserveCapacity(response.contents.count)
        var effectiveResult = response.result
        for (index, descriptor) in response.contents.enumerated() {
            let payload = payloads[index] ?? Data()
            if effectiveResult == .success, payload.count != descriptor.byteCount {
                effectiveResult = .ioError
                values.removeAll()
                break
            }
            values.append((descriptor.mime, payload))
        }
        let valueData = values.flatMap { [Data($0.0.utf8), $0.1] }
        let valueAllocations = valueData.map { value -> UnsafeMutablePointer<UInt8> in
            let pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, value.count))
            value.copyBytes(to: pointer, count: value.count)
            return pointer
        }
        let availableData = response.available.map { Data($0.utf8) }
        let availableAllocations = availableData.map { value -> UnsafeMutablePointer<UInt8> in
            let pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, value.count))
            value.copyBytes(to: pointer, count: value.count)
            return pointer
        }
        defer {
            valueAllocations.forEach { $0.deallocate() }
            availableAllocations.forEach { $0.deallocate() }
        }
        let contents = values.indices.map { index in
            GhosttyClipboardContent(
                mime: GhosttyString(ptr: valueAllocations[index * 2], len: valueData[index * 2].count),
                data: GhosttyString(ptr: valueAllocations[index * 2 + 1], len: valueData[index * 2 + 1].count)
            )
        }
        let available = response.available.indices.map { index in
            GhosttyString(ptr: availableAllocations[index], len: availableData[index].count)
        }
        completingClipboardRead = true
        defer { completingClipboardRead = false }
        contents.withUnsafeBufferPointer { contents in
            available.withUnsafeBufferPointer { available in
                var reply = GhosttyClipboardReadReply(
                    size: MemoryLayout<GhosttyClipboardReadReply>.size,
                    result: clipboardReadResult(effectiveResult),
                    contents: contents.baseAddress,
                    contents_len: contents.count,
                    available: available.baseAddress,
                    available_len: available.count,
                    remember: response.remember
                )
                _ = ghostty_terminal_clipboard_read_complete(terminal, pending.token, &reply)
            }
        }
    }

    private func pendingClipboardRequest(_ id: UUID) -> MuxClipboardRequest? {
        _pendingClipboardRequests.removeValue(forKey: id)
    }

    func denyClipboardRequests() {
        let pending = Array(_pendingClipboardRequests.values)
        clipboardResponseBytes.removeAll(keepingCapacity: false)
        for request in pending {
            completeClipboard(requestID: request.id, response: .init(
                requestID: request.id, result: .denied, contents: [],
                available: [], remember: false
            ))
        }
    }

    private func clipboardWriteResult(_ result: MuxClipboardResult) -> GhosttyClipboardWriteResult {
        switch result {
        case .success: GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS
        case .denied: GHOSTTY_CLIPBOARD_WRITE_RESULT_DENIED
        case .unsupported: GHOSTTY_CLIPBOARD_WRITE_RESULT_UNSUPPORTED
        case .busy: GHOSTTY_CLIPBOARD_WRITE_RESULT_BUSY
        case .invalidData: GHOSTTY_CLIPBOARD_WRITE_RESULT_INVALID_DATA
        case .ioError: GHOSTTY_CLIPBOARD_WRITE_RESULT_IO_ERROR
        }
    }

    private func clipboardReadResult(_ result: MuxClipboardResult) -> GhosttyClipboardReadResult {
        switch result {
        case .success: GHOSTTY_CLIPBOARD_READ_RESULT_SUCCESS
        case .denied, .invalidData: GHOSTTY_CLIPBOARD_READ_RESULT_DENIED
        case .unsupported: GHOSTTY_CLIPBOARD_READ_RESULT_UNSUPPORTED
        case .busy: GHOSTTY_CLIPBOARD_READ_RESULT_BUSY
        case .ioError: GHOSTTY_CLIPBOARD_READ_RESULT_IO_ERROR
        }
    }

    func handleTerminalReset() {
        atPrompt = false
        retainedTitle = ""
        retainedPWD = ""
        retainedUserVars.removeAll()
        updateOmpSessionFile(nil)
        tspSession.handleFullReset()
    }

    func handlePromptStart() {
        atPrompt = true
        // Mirrors clear omp's session file on prompt start; keep the replay consistent.
        retainedUserVars.removeAll()
        updateOmpSessionFile(nil)
        tspSession.handlePromptStart()
        if published { onPromptStart?(id) }
    }

    func handlePromptEnded() {
        atPrompt = false
    }

    func refreshProcessMetadata() {
        guard !closed else { return }
        let oldForeground = metadata.foregroundPID
        let foreground = cterm_pty_foreground_pid(masterFD)
        var executable: String?
        var cwd: String?
        if foreground > 0 {
            var exeBuffer = [CChar](repeating: 0, count: 1024)
            var cwdBuffer = [CChar](repeating: 0, count: 4096)
            _ = cterm_proc_info(
                foreground,
                &exeBuffer, exeBuffer.count,
                &cwdBuffer, cwdBuffer.count
            )
            let exeString = decodeCStringBuffer(exeBuffer)
            if !exeString.isEmpty { executable = exeString }
            let cwdString = decodeCStringBuffer(cwdBuffer)
            if !cwdString.isEmpty { cwd = cwdString }
        }
        var passwordInput = false
        _ = cterm_pty_password_input(masterFD, &passwordInput)
        let newForeground: pid_t? = foreground > 0 ? foreground : nil
        metadata = MuxProcessMetadata(
            foregroundPID: newForeground,
            executableBasename: executable ?? metadata.executableBasename,
            workingDirectory: (cwd?.isEmpty == false ? cwd : nil) ?? metadata.workingDirectory,
            echoEnabled: !passwordInput
        )
        if oldForeground != newForeground,
           let titleOwnerPID,
           titleOwnerPID != newForeground,
           !retainedTitle.isEmpty {
            retainedTitle = ""
            self.titleOwnerPID = nil
            if published { onDisplay?(id, Data("\u{1b}]2;\u{1b}\\".utf8)) }
        }
    }

    private func terminalMemoryUsage() -> GhosttyTerminalMemoryUsage? {
        var usage = GhosttyTerminalMemoryUsage()
        usage.size = MemoryLayout<GhosttyTerminalMemoryUsage>.size
        guard ghostty_terminal_get(
            terminal,
            GHOSTTY_TERMINAL_DATA_MEMORY_USAGE,
            &usage
        ) == GHOSTTY_SUCCESS else { return nil }
        return usage
    }

    func retainedMemoryUsage() -> Int {
        guard let usage = terminalMemoryUsage() else { return tspSession.retainedMemoryBytes }
        let total = usage.primary_resident_bytes + usage.alternate_resident_bytes
            + usage.primary_image_bytes + usage.alternate_image_bytes
        return Int(clamping: total) + tspSession.retainedMemoryBytes
    }



    @discardableResult
    func reclaimRetainedState(
        toward target: Int,
        protection: TspReclaimProtection = TspReclaimProtection()
    ) -> Int {
        let before = retainedMemoryUsage()
        guard before > target else { return 0 }
        if let usage = terminalMemoryUsage() {
            var limit = MuxRetention.primaryScrollbackLimit(
                primaryResidentBytes: Int(clamping: usage.primary_resident_bytes),
                totalRetainedBytes: before,
                targetRetainedBytes: target
            )
            _ = ghostty_terminal_set(
                terminal,
                GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES,
                &limit
            )
            var normal = MuxLimits.retainedBytes
            _ = ghostty_terminal_set(
                terminal,
                GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES,
                &normal
            )
        }
        let afterTerminal = retainedMemoryUsage()
        if afterTerminal > target {
            _ = tspSession.reclaimRetainedState(
                toward: max(0, target - max(0, afterTerminal - tspSession.retainedMemoryBytes)),
                protection: protection
            )
        }
        return max(0, before - retainedMemoryUsage())
    }

    func terminate(reportExit: Bool = false) {
        closeResources(terminate: true)
        beginReap(reportExit: reportExit, forceAfterDelay: true)
    }

    private func decodeCStringBuffer(_ buffer: [CChar]) -> String {
        let count = buffer.firstIndex(of: 0) ?? buffer.count
        return String(decoding: buffer.prefix(count).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private var isReaping: Bool {
        #if canImport(Darwin)
        if processSource != nil { return true }
        #endif
        return processPollTimer != nil
    }

    private func finishExit() {
        guard exitedStatus == nil, !isReaping else { return }
        readSource?.cancel(); readSource = nil
        writeSource?.cancel(); writeSource = nil
        closed = true
        beginReap(reportExit: true, forceAfterDelay: false)
    }

    private func beginReap(reportExit: Bool, forceAfterDelay: Bool) {
        reportExitWhenReaped = reportExitWhenReaped || reportExit
        if reapChildIfReady() { return }
        reapKeepAlive = self
        #if canImport(Darwin)
        if processSource == nil {
            let source = DispatchSource.makeProcessSource(
                identifier: childPID,
                eventMask: .exit,
                queue: queue
            )
            processSource = source
            source.setEventHandler { [weak self] in
                _ = self?.reapChildIfReady()
            }
            source.resume()
        }
        #endif
        if processPollTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            processPollTimer = timer
            #if canImport(Darwin)
            let interval: DispatchTimeInterval = .milliseconds(50)
            #else
            let interval: DispatchTimeInterval = .milliseconds(25)
            #endif
            timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(10))
            timer.setEventHandler { [weak self] in
                _ = self?.reapChildIfReady()
            }
            timer.resume()
        }
        if forceAfterDelay, reapTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            reapTimer = timer
            timer.schedule(deadline: .now() + 2)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                _ = kill(-self.childPID, SIGKILL)
                _ = self.reapChildIfReady()
            }
            timer.resume()
        }
    }

    @discardableResult
    private func reapChildIfReady() -> Bool {
        guard exitedStatus == nil else { return true }
        var status: Int32 = 0
        var exited = false
        let result = cterm_pty_wait(childPID, &status, &exited)
        if result == ECHILD {
            status = -1
        } else {
            guard result == 0, exited else { return false }
        }
        exitedStatus = status
        #if canImport(Darwin)
        processSource?.cancel(); processSource = nil
        #endif
        processPollTimer?.cancel(); processPollTimer = nil
        reapTimer?.cancel(); reapTimer = nil
        retainedUserVars.removeAll()
        updateOmpSessionFile(nil)
        tspSession.handleProcessExit()
        if published, reportExitWhenReaped { onExit?(id, status) }
        let reaped = onReaped
        onReaped = nil
        reapKeepAlive = nil
        reaped?()
        return true
    }

    private func closeResources(terminate: Bool) {
        guard !closed else { return }
        closed = true
        statusSource?.cancel(); statusSource = nil
        readSource?.cancel(); readSource = nil
        writeSource?.cancel(); writeSource = nil
        pendingWrites = MuxWriteQueue()
        if terminate { _ = cterm_pty_terminate(childPID) }
    }
}
