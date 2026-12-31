import AppKit
import Foundation
import GhosttyKit
import UniformTypeIdentifiers

struct CBridgeTransfer<Value>: @unchecked Sendable {
    nonisolated(unsafe) let value: Value

    nonisolated init(value: Value) {
        self.value = value
    }
}

nonisolated private final class GhosttyCallbackContext: @unchecked Sendable {
    nonisolated(unsafe) weak var runtime: GhosttyRuntime?
}

nonisolated private func ghosttyWakeupCallback(_ userdata: UnsafeMutableRawPointer?) {
    GhosttyRuntime.wakeup(userdata)
}

nonisolated private func ghosttyActionCallback(
    _ app: ghostty_app_t?,
    _ target: ghostty_target_s,
    _ action: ghostty_action_s
) -> Bool {
    GhosttyRuntime.action(app, target: target, action: action)
}

nonisolated private func ghosttyReadClipboardCallback(
    _ userdata: UnsafeMutableRawPointer?,
    _ location: ghostty_clipboard_e,
    _ state: UnsafeMutableRawPointer?,
    _ mimes: UnsafePointer<UnsafePointer<CChar>?>?,
    _ count: Int,
    _ list: Bool
) -> ghostty_clipboard_read_result_e {
    GhosttyRuntime.readClipboard(
        userdata,
        location: location,
        state: state,
        mimes: mimes,
        count: count,
        list: list
    )
}

nonisolated private func ghosttyConfirmReadClipboardCallback(
    _ userdata: UnsafeMutableRawPointer?,
    _ confirmation: UnsafePointer<ghostty_clipboard_confirm_s>?,
    _ state: UnsafeMutableRawPointer?,
    _ request: ghostty_clipboard_request_e
) {
    GhosttyRuntime.confirmReadClipboard(
        userdata,
        confirmation: confirmation,
        state: state,
        request: request
    )
}

nonisolated private func ghosttyWriteClipboardCallback(
    _ userdata: UnsafeMutableRawPointer?,
    _ location: ghostty_clipboard_e,
    _ contents: UnsafePointer<ghostty_clipboard_content_s>?,
    _ count: Int,
    _ confirm: Bool
) {
    GhosttyRuntime.writeClipboard(
        userdata,
        location: location,
        contents: contents,
        count: count,
        confirm: confirm
    )
}

nonisolated private func ghosttyCloseSurfaceCallback(
    _ userdata: UnsafeMutableRawPointer?,
    _ processAlive: Bool
) {
    GhosttyRuntime.closeSurface(userdata, processAlive: processAlive)
}


@MainActor
final class GhosttyRuntime {
    enum StartupError: LocalizedError {
        case initializationFailed(Int32)
        case configurationAllocationFailed
        case configurationDiagnostics([String])
        case applicationAllocationFailed

        var errorDescription: String? {
            switch self {
            case .initializationFailed(let code):
                "Ghostty initialization failed (code \(code))."
            case .configurationAllocationFailed:
                "Ghostty could not allocate its configuration."
            case .configurationDiagnostics(let messages):
                "Ghostty rejected cTerm's built-in configuration:\n\(messages.joined(separator: "\n"))"
            case .applicationAllocationFailed:
                "Ghostty could not create its application runtime."
            }
        }
    }

    final class CArgumentVector {
        let count: Int
        let pointer: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>

        init(_ arguments: [String]) {
            count = arguments.count
            pointer = .allocate(capacity: arguments.count + 1)
            for (index, argument) in arguments.enumerated() {
                pointer[index] = strdup(argument)
            }
            pointer[arguments.count] = nil
        }

        isolated deinit {
            for index in 0..<count { free(pointer[index]) }
            pointer.deallocate()
        }
    }

    struct ClipboardContent {
        let mime: String
        let data: Data

        init(mime: String, data: Data) {
            self.mime = mime
            self.data = data
        }

        init?(cValue: ghostty_clipboard_content_s) {
            mime = String(cString: cValue.mime)
            data = cValue.len == 0 ? Data() : Data(bytes: cValue.data, count: cValue.len)
        }
    }

    final class ClipboardConfirmationRequest {
        let message: String
        let details: String
        let canRemember: Bool
        let previewImage: NSImage?
        private var surface: ghostty_surface_t?
        private var completion: ((ghostty_surface_t, Bool, Bool) -> Void)?

        init(
            surface: ghostty_surface_t,
            message: String,
            details: String,
            canRemember: Bool = false,
            previewImage: NSImage? = nil,
            completion: @escaping (ghostty_surface_t, Bool, Bool) -> Void
        ) {
            self.surface = surface
            self.message = message
            self.details = details
            self.canRemember = canRemember
            self.previewImage = previewImage
            self.completion = completion
        }

        isolated deinit {
            finish(confirmed: false, remember: false)
        }

        func resolve(confirmed: Bool, remember: Bool) {
            finish(confirmed: confirmed, remember: remember)
        }

        private func finish(confirmed: Bool, remember: Bool) {
            guard let completion, let surface else {
                self.surface = nil
                self.completion = nil
                return
            }
            self.surface = nil
            self.completion = nil
            completion(surface, confirmed, remember)
        }
    }

    static let configurationArguments = MuxTerminalProfile.ghosttyConfigurationArguments + [
        "--clipboard-read=allow",
        "--clipboard-write=allow",
    ]

    private let arguments: CArgumentVector
    private let callbackContext = GhosttyCallbackContext()
    private var config: ghostty_config_t?
    private var app: ghostty_app_t?

    init() throws {
        arguments = CArgumentVector(Self.configurationArguments)
        callbackContext.runtime = self
        let result = ghostty_init(UInt(arguments.count), arguments.pointer)
        guard result == GHOSTTY_SUCCESS else { throw StartupError.initializationFailed(result) }

        guard let config = ghostty_config_new() else {
            throw StartupError.configurationAllocationFailed
        }
        self.config = config
        ghostty_config_load_cli_args(config)
        ghostty_config_finalize(config)

        let diagnostics = (0..<ghostty_config_diagnostics_count(config)).map { index in
            let diagnostic = ghostty_config_get_diagnostic(config, index)
            return String(cString: diagnostic.message)
        }
        guard diagnostics.isEmpty else { throw StartupError.configurationDiagnostics(diagnostics) }

        var runtimeConfig = ghostty_runtime_config_s(
            userdata: Unmanaged.passUnretained(callbackContext).toOpaque(),
            supports_selection_clipboard: true,
            wakeup_cb: ghosttyWakeupCallback,
            action_cb: ghosttyActionCallback,
            read_clipboard_cb: ghosttyReadClipboardCallback,
            confirm_read_clipboard_cb: ghosttyConfirmReadClipboardCallback,
            write_clipboard_cb: ghosttyWriteClipboardCallback,
            close_surface_cb: ghosttyCloseSurfaceCallback,
            tsp_sync_cb: nil
        )
        guard let app = ghostty_app_new(&runtimeConfig, config) else {
            throw StartupError.applicationAllocationFailed
        }
        self.app = app
        ghostty_app_set_focus(app, NSApp.isActive)
        ghostty_app_set_color_scheme(app, GHOSTTY_COLOR_SCHEME_DARK)

        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(applicationDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(applicationDidResignActive),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(keyboardSelectionDidChange),
            name: NSTextInputContext.keyboardSelectionDidChangeNotification,
            object: nil
        )
    }

    isolated deinit {
        shutdown()
    }

    func shutdown() {
        NotificationCenter.default.removeObserver(self)
        callbackContext.runtime = nil
        if let app {
            ghostty_app_free(app)
            self.app = nil
        }
        if let config {
            ghostty_config_free(config)
            self.config = nil
        }
    }

    var cApp: ghostty_app_t { app! }
    var needsConfirmQuit: Bool { app.map(ghostty_app_needs_confirm_quit) ?? false }

    @objc private func applicationDidBecomeActive() {
        if let app { ghostty_app_set_focus(app, true) }
    }

    @objc private func applicationDidResignActive() {
        if let app { ghostty_app_set_focus(app, false) }
    }

    @objc private func keyboardSelectionDidChange() {
        if let app { ghostty_app_keyboard_changed(app) }
    }

    private func tick() {
        if let app { ghostty_app_tick(app) }
    }

    func drainPendingActionsBeforeExternalEnqueue() {
        tick()
    }

    nonisolated fileprivate static func wakeup(_ userdata: UnsafeMutableRawPointer?) {
        guard let userdata else { return }
        let context = Unmanaged<GhosttyCallbackContext>.fromOpaque(userdata).takeUnretainedValue()
        guard let runtime = context.runtime else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                runtime.tick()
            }
        }
    }

    nonisolated fileprivate static func action(
        _ app: ghostty_app_t?,
        target: ghostty_target_s,
        action: ghostty_action_s
    ) -> Bool {
        precondition(Thread.isMainThread)
        return MainActor.assumeIsolated { handleAction(target: target, action: action) }
    }

    private static func handleAction(target: ghostty_target_s, action: ghostty_action_s) -> Bool {
        let surfaceView = surfaceView(for: target)
        switch action.tag {
        case GHOSTTY_ACTION_SET_TITLE:
            guard let surfaceView else { return false }
            surfaceView.setTerminalTitle(String(cString: action.action.set_title.title))
            return true
        case GHOSTTY_ACTION_SET_TAB_TITLE:
            guard let surfaceView else { return false }
            surfaceView.setTerminalTitle(String(cString: action.action.set_tab_title.title))
            return true
        case GHOSTTY_ACTION_PWD:
            guard let surfaceView, let cPwd = action.action.pwd.pwd else { return false }
            surfaceView.setWorkingDirectory(String(cString: cPwd))
            return true
        case GHOSTTY_ACTION_SET_WINDOW_TITLE:
            return false
        case GHOSTTY_ACTION_SECURE_INPUT:
            guard let surfaceView else { return false }
            surfaceView.setSecureInput(action.action.secure_input)
            return true
        case GHOSTTY_ACTION_MOUSE_SHAPE:
            guard let surfaceView else { return false }
            surfaceView.setMouseShape(action.action.mouse_shape)
            return true
        case GHOSTTY_ACTION_MOUSE_VISIBILITY:
            guard let surfaceView else { return false }
            surfaceView.setMouseVisible(action.action.mouse_visibility == GHOSTTY_MOUSE_VISIBLE)
            return true
        case GHOSTTY_ACTION_MOUSE_OVER_LINK:
            guard let surfaceView else { return false }
            let value = action.action.mouse_over_link
            let string = value.len == 0 ? nil : String(
                data: Data(bytes: value.url, count: value.len), encoding: .utf8
            )
            surfaceView.setHoveredURL(string)
            return true
        case GHOSTTY_ACTION_CELL_SIZE:
            guard let surfaceView else { return false }
            surfaceView.setCellSize(action.action.cell_size)
            return true
        case GHOSTTY_ACTION_RENDERER_HEALTH:
            guard let surfaceView else { return false }
            surfaceView.setRendererHealthy(action.action.renderer_health == GHOSTTY_RENDERER_HEALTH_HEALTHY)
            return true
        case GHOSTTY_ACTION_RING_BELL:
            guard let surfaceView else { return false }
            surfaceView.ringBell()
            return true
        case GHOSTTY_ACTION_OPEN_URL:
            guard let surfaceView else { return false }
            return openURL(action.action.open_url, source: surfaceView)
        case GHOSTTY_ACTION_START_SEARCH:
            guard let surfaceView else { return false }
            let needle = action.action.start_search.needle.map { String(cString: $0) }
            surfaceView.handleStartSearch(needle: needle)
            return true
        case GHOSTTY_ACTION_END_SEARCH:
            guard let surfaceView else { return false }
            surfaceView.handleEndSearch()
            return true
        case GHOSTTY_ACTION_SEARCH_TOTAL:
            guard let surfaceView else { return false }
            let raw = action.action.search_total.total
            surfaceView.handleSearchTotal(raw < 0 ? nil : raw)
            return true
        case GHOSTTY_ACTION_SEARCH_SELECTED:
            guard let surfaceView else { return false }
            let raw = action.action.search_selected.selected
            surfaceView.handleSearchSelected(raw < 0 ? nil : raw)
            return true
        case GHOSTTY_ACTION_SCROLLBAR:
            guard let surfaceView else { return false }
            let sb = action.action.scrollbar
            surfaceView.handleScrollbar(total: sb.total, offset: sb.offset, len: sb.len)
            return true
        case GHOSTTY_ACTION_DESKTOP_NOTIFICATION:
            guard let surfaceView else { return false }
            let notif = action.action.desktop_notification
            let title = notif.title.map { String(cString: $0) } ?? ""
            let body = notif.body.map { String(cString: $0) } ?? ""
            surfaceView.handleDesktopNotification(title: title, body: body)
            return true
        case GHOSTTY_ACTION_PROGRESS_REPORT:
            guard let surfaceView else { return false }
            let report = action.action.progress_report
            let pct: Int? = report.progress >= 0 ? Int(report.progress) : nil
            let state: PaneProgressState
            switch report.state {
            case GHOSTTY_PROGRESS_STATE_REMOVE:
                state = .hidden
            case GHOSTTY_PROGRESS_STATE_SET:
                state = .set(pct ?? 0)
            case GHOSTTY_PROGRESS_STATE_ERROR:
                state = .error(pct)
            case GHOSTTY_PROGRESS_STATE_PAUSE:
                state = .pause(pct)
            case GHOSTTY_PROGRESS_STATE_INDETERMINATE:
                state = .indeterminate
            default:
                state = .hidden
            }
            surfaceView.handleProgressReport(state)
            return true
        case GHOSTTY_ACTION_TSP_APC:
            // External mirrors never consume producer TSP. The daemon applies it
            // authoritatively and sends canonical updates over the mux protocol.
            return surfaceView != nil
        case GHOSTTY_ACTION_TSP_RESET:
            guard let surfaceView else { return false }
            switch action.action.tsp_reset {
            case GHOSTTY_ACTION_TSP_RESET_PROMPT_START:
                surfaceView.handleTspPromptStart()
            case GHOSTTY_ACTION_TSP_RESET_FULL_RESET:
                surfaceView.handleTspFullReset()
            default:
                surfaceView.handleTspFullReset()
            }
            return true
        case GHOSTTY_ACTION_PROGRAM_STATUS:
            guard let surfaceView else { return false }
            let ps = action.action.program_status
            let data = (ps.ptr != nil && ps.len > 0)
                ? Data(bytes: ps.ptr!, count: ps.len)
                : Data()
            surfaceView.handleProgramStatus(data)
            return true
        case GHOSTTY_ACTION_USER_VAR:
            guard let surfaceView else { return false }
            let uv = action.action.user_var
            let data = (uv.ptr != nil && uv.len > 0)
                ? Data(bytes: uv.ptr!, count: uv.len)
                : Data()
            surfaceView.handleUserVar(data)
            return true
        case GHOSTTY_ACTION_EXTERNAL_WRITE:
            guard let surfaceView else { return false }
            let write = action.action.external_write
            guard let pointer = write.ptr, write.len > 0 else { return true }
            surfaceView.forwardExternalWrite(Data(bytes: pointer, count: write.len))
            return true
        case GHOSTTY_ACTION_EXTERNAL_RESIZE_REQUEST:
            guard let surfaceView else { return false }
            let resize = action.action.external_resize_request
            surfaceView.forwardExternalResize(MuxPaneSize(
                rows: resize.rows,
                columns: resize.columns,
                cellWidthPixels: UInt16(clamping: Int(resize.cell_width_px)),
                cellHeightPixels: UInt16(clamping: Int(resize.cell_height_px)),
                cellWidthPoints: resize.cell_width_points,
                cellHeightPoints: resize.cell_height_points
            ))
            return true
        case GHOSTTY_ACTION_EXTERNAL_INPUT_COMPLETE:
            guard let surfaceView else { return false }
            surfaceView.externalInputDidComplete(generation: action.action.external_input_complete)
            return true
        case GHOSTTY_ACTION_SHOW_CHILD_EXITED:
            // External mirrors own no child process. Only daemon paneExit
            // messages may transition a mirror into the exited state.
            return false
        default:
            return false
        }
    }

    private static func surfaceView(for target: ghostty_target_s) -> GhosttySurfaceView? {
        guard target.tag == GHOSTTY_TARGET_SURFACE,
              let surface = target.target.surface,
              let userdata = ghostty_surface_userdata(surface) else { return nil }
        return Unmanaged<GhosttySurfaceView>.fromOpaque(userdata).takeUnretainedValue()
    }

    private enum OpenURLKind {
        case osc8
        case unknown
        case text
        case other
    }

    private static func openURL(
        _ action: ghostty_action_open_url_s,
        source: GhosttySurfaceView
    ) -> Bool {
        guard let value = String(
            data: Data(bytes: action.url, count: Int(action.len)), encoding: .utf8
        ) else { return true }
        let kind: OpenURLKind = switch action.kind {
        case GHOSTTY_ACTION_OPEN_URL_KIND_OSC8: .osc8
        case GHOSTTY_ACTION_OPEN_URL_KIND_UNKNOWN: .unknown
        case GHOSTTY_ACTION_OPEN_URL_KIND_TEXT: .text
        default: .other
        }
        DispatchQueue.main.async { [weak source] in
            guard let source, let window = source.owner?.window else { return }
            openURL(value, kind: kind, window: window)
        }
        return true
    }

    private static func openURL(_ value: String, kind: OpenURLKind, window: NSWindow) {
        if kind == .osc8 || kind == .unknown {
            let expanded: String
            if kind == .unknown,
               URL(string: value)?.scheme == nil,
               !UntrustedURL.containsUnsafeCharacters(value) {
                expanded = URL(filePath: NSString(string: value).standardizingPath).absoluteString
            } else {
                expanded = value
            }
            let target = UntrustedURL(expanded)
            switch target.decision {
            case .allow(let url): _ = NSWorkspace.shared.open(url)
            case .confirm(let url):
                UntrustedURLAlert.presentConfirmation(
                    for: url,
                    displayString: target.displayString,
                    on: window
                )
            case .deny(let reason):
                UntrustedURLAlert.presentBlock(
                    reason: reason,
                    displayString: target.displayString,
                    on: window
                )
            }
            return
        }

        let url: URL
        if let candidate = URL(string: value), candidate.scheme != nil {
            url = candidate
        } else {
            url = URL(filePath: NSString(string: value).standardizingPath)
        }
        if kind == .text {
            let contentType = UTType(filenameExtension: url.pathExtension) ?? .plainText
            if let editor = defaultApplicationURL(for: contentType)
                ?? defaultApplicationURL(for: .plainText) {
                NSWorkspace.shared.open(
                    [url],
                    withApplicationAt: editor,
                    configuration: NSWorkspace.OpenConfiguration()
                )
                return
            }
        }
        NSWorkspace.shared.open(url)
    }

    private static func defaultApplicationURL(for contentType: UTType) -> URL? {
        LSCopyDefaultApplicationURLForContentType(
            contentType.identifier as CFString,
            .all,
            nil
        )?.takeRetainedValue() as? URL
    }

    nonisolated fileprivate static func closeSurface(
        _ userdata: UnsafeMutableRawPointer?,
        processAlive: Bool
    ) {
        precondition(Thread.isMainThread)
        let arguments = CBridgeTransfer(value: (userdata, processAlive))
        MainActor.assumeIsolated {
            let (userdata, processAlive) = arguments.value
            guard let surface = surfaceView(from: userdata) else { return }
            DispatchQueue.main.async {
                surface.didRequestClose(processAlive: processAlive)
            }
        }
    }

    nonisolated fileprivate static func readClipboard(
        _ userdata: UnsafeMutableRawPointer?,
        location: ghostty_clipboard_e,
        state: UnsafeMutableRawPointer?,
        mimes: UnsafePointer<UnsafePointer<CChar>?>?,
        count: Int,
        list: Bool
    ) -> ghostty_clipboard_read_result_e {
        precondition(Thread.isMainThread)
        let arguments = CBridgeTransfer(value: (userdata, location, state, mimes, count, list))
        return MainActor.assumeIsolated {
            let (userdata, location, state, mimes, count, list) = arguments.value
            guard let view = surfaceView(from: userdata), let surface = view.cSurface else {
                return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED
            }
            guard !view.isApplyingCheckpoint else {
                return GHOSTTY_CLIPBOARD_READ_UNAVAILABLE
            }
            guard let pasteboard = pasteboard(for: location) else {
                return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED
            }
            var contents: [ClipboardContent] = []
            var seen = Set<String>()
            if let mimes {
                for index in 0..<count {
                    guard let pointer = mimes[index] else { continue }
                    let mime = String(cString: pointer)
                    guard seen.insert(mime).inserted,
                          let data = requestedData(mime: mime, pasteboard: pasteboard) else { continue }
                    contents.append(ClipboardContent(mime: mime, data: data))
                }
            }
            let available = list ? availableMIMETypes(from: pasteboard) : []
            guard !contents.isEmpty || list else { return GHOSTTY_CLIPBOARD_READ_UNAVAILABLE }
            completeClipboardRequest(surface, contents: contents, available: available, state: state)
            return GHOSTTY_CLIPBOARD_READ_STARTED
        }
    }

    nonisolated fileprivate static func confirmReadClipboard(
        _ userdata: UnsafeMutableRawPointer?,
        confirmation: UnsafePointer<ghostty_clipboard_confirm_s>?,
        state: UnsafeMutableRawPointer?,
        request: ghostty_clipboard_request_e
    ) {
        precondition(Thread.isMainThread)
        let arguments = CBridgeTransfer(value: (userdata, confirmation, state, request))
        MainActor.assumeIsolated {
            let (userdata, confirmation, state, request) = arguments.value
            guard let view = surfaceView(from: userdata), let surface = view.cSurface else { return }
            if view.isApplyingCheckpoint {
                ghostty_surface_deny_clipboard_request(surface, state)
                return
            }
            guard let confirmation else {
                ghostty_surface_deny_clipboard_request(surface, state)
                return
            }
            let value = confirmation.pointee
            var contents: [ClipboardContent] = []
            if let source = value.contents {
                for index in 0..<value.contents_len {
                    if let item = ClipboardContent(cValue: source[index]) { contents.append(item) }
                }
            }
            var available: [String] = []
            if let source = value.available {
                for index in 0..<value.available_len {
                    if let pointer = source[index] { available.append(String(cString: pointer)) }
                }
            }
            let details = contents.first(where: { baseMIMEType($0.mime) == "text/plain" })
                .flatMap { String(data: $0.data, encoding: .utf8) }
                ?? contents.map { "\($0.mime) (\($0.data.count) bytes)" }.joined(separator: "\n")
            let image = contents.lazy.filter { $0.mime.hasPrefix("image/") }.compactMap { NSImage(data: $0.data) }.first
            let message = requestMessage(request)
            let pending = ClipboardConfirmationRequest(
                surface: surface,
                message: message,
                details: details,
                canRemember: value.can_remember,
                previewImage: image
            ) { surface, confirmed, remember in
                if confirmed {
                    completeClipboardRequest(
                        surface,
                        contents: contents,
                        available: available,
                        state: state,
                        confirmed: true,
                        remember: remember
                    )
                } else {
                    ghostty_surface_deny_clipboard_request(surface, state)
                }
            }
            view.installClipboardRequest(pending)
            presentClipboardRequest(pending, for: view)
        }
    }

    nonisolated fileprivate static func writeClipboard(
        _ userdata: UnsafeMutableRawPointer?,
        location: ghostty_clipboard_e,
        contents: UnsafePointer<ghostty_clipboard_content_s>?,
        count: Int,
        confirm: Bool
    ) {
        precondition(Thread.isMainThread)
        let arguments = CBridgeTransfer(value: (userdata, location, contents, count, confirm))
        MainActor.assumeIsolated {
            let (userdata, location, contents, count, confirm) = arguments.value
            guard let view = surfaceView(from: userdata),
                  let surface = view.cSurface,
                  let pasteboard = pasteboard(for: location),
                  let contents, count > 0 else { return }
            guard !view.isApplyingCheckpoint else { return }
            let copied = (0..<count).compactMap { ClipboardContent(cValue: contents[$0]) }
            guard !copied.isEmpty else { return }
            let write = { writeClipboardContents(copied, to: pasteboard) }
            guard confirm else {
                write()
                return
            }
            let details = copied.first(where: { baseMIMEType($0.mime) == "text/plain" })
                .flatMap { String(data: $0.data, encoding: .utf8) }
                ?? copied.map { "\($0.mime) (\($0.data.count) bytes)" }.joined(separator: "\n")
            let pending = ClipboardConfirmationRequest(
                surface: surface,
                message: "A terminal program wants to write to your clipboard.",
                details: details
            ) { _, confirmed, _ in
                if confirmed { write() }
            }
            view.installClipboardRequest(pending)
            presentClipboardRequest(pending, for: view)
        }
    }

    func fulfillMuxClipboard(
        _ request: MuxClipboardRequest,
        payloads: [Data],
        isValid: @escaping () -> Bool,
        completion: @escaping (
            [MuxClipboardContentDescriptor],
            [Data],
            [String],
            MuxClipboardResult
        ) -> Void
    ) {
        guard isValid() else {
            completion([], [], [], .denied)
            return
        }
        guard let pasteboard = Self.pasteboard(for: request.location) else {
            completion([], [], [], .unsupported)
            return
        }
        switch request.kind {
        case .read:
            let values = request.mimes.compactMap { mime -> (String, Data)? in
                Self.requestedData(mime: mime, pasteboard: pasteboard).map { (mime, $0) }
            }
            let available = request.list ? Self.availableMIMETypes(from: pasteboard) : []
            completion(
                values.map { .init(mime: $0.0, byteCount: $0.1.count) },
                values.map(\.1), available, .success
            )
        case .write:
            guard payloads.count == request.contents.count else {
                completion([], [], [], .invalidData)
                return
            }
            let values = zip(request.contents, payloads).map {
                ClipboardContent(mime: $0.0.mime, data: $0.1)
            }
            Self.writeClipboardContents(values, to: pasteboard)
            completion([], [], [], .success)
        }
    }

    private static func pasteboard(for location: MuxClipboardLocation) -> NSPasteboard? {
        switch location {
        case .standard: .general
        case .selection: selectionPasteboard
        case .primary: nil
        }
    }

    private static func surfaceView(from userdata: UnsafeMutableRawPointer?) -> GhosttySurfaceView? {
        guard let userdata else { return nil }
        return Unmanaged<GhosttySurfaceView>.fromOpaque(userdata).takeUnretainedValue()
    }

    private static let selectionPasteboard = NSPasteboard(name: .init("com.cmlad.cterm.selection"))

    private static func pasteboard(for location: ghostty_clipboard_e) -> NSPasteboard? {
        switch location {
        case GHOSTTY_CLIPBOARD_STANDARD: .general
        case GHOSTTY_CLIPBOARD_SELECTION: selectionPasteboard
        case GHOSTTY_CLIPBOARD_PRIMARY: nil
        default: nil
        }
    }

    private static func baseMIMEType(_ mime: String) -> String {
        mime.prefix(while: { $0 != ";" }).trimmingCharacters(in: .whitespaces).lowercased()
    }

    private static func supportsUTF8Charset(_ mime: String) -> Bool {
        guard let semi = mime.firstIndex(of: ";") else { return true }
        for param in mime[mime.index(after: semi)...].split(separator: ";") {
            let parts = param.split(separator: "=", maxSplits: 1)
            guard parts.count == 2,
                  parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "charset" else { continue }
            let charset = parts[1]
                .trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                .lowercased()
            return charset == "utf-8" || charset == "utf8" || charset == "us-ascii" || charset == "ascii"
        }
        return true
    }

    private static func pasteboardType(for mime: String) -> NSPasteboard.PasteboardType {
        let base = baseMIMEType(mime)
        if base == "text/plain" { return .string }
        if let type = UTType(mimeType: base) {
            return NSPasteboard.PasteboardType(type.identifier)
        }
        return NSPasteboard.PasteboardType(base)
    }

    private static func shellEscape(_ value: String) -> String {
        var escaped = value
        for character in "\\ ()[]{}<>\"'`!#$&;|*?\t" {
            escaped = escaped.replacingOccurrences(
                of: String(character),
                with: "\\\(character)"
            )
        }
        return escaped
    }

    private static func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
        (pasteboard.pasteboardItems ?? []).compactMap { item in
            guard let propertyList = item.propertyList(forType: .fileURL),
                  let url = NSURL(
                    pasteboardPropertyList: propertyList,
                    ofType: .fileURL
                  ) as URL?,
                  url.isFileURL else { return nil }
            return url
        }
    }

    private static func opinionatedString(from pasteboard: NSPasteboard) -> String? {
        let strings = (pasteboard.pasteboardItems ?? []).compactMap { item -> String? in
            if let propertyList = item.propertyList(forType: .fileURL),
               let url = NSURL(
                   pasteboardPropertyList: propertyList,
                   ofType: .fileURL
               ) as URL?,
               url.isFileURL {
                return shellEscape(url.path)
            }
            return item.string(forType: .string)
        }
        return strings.isEmpty ? nil : strings.joined(separator: " ")
    }

    private static func requestedData(mime: String, pasteboard: NSPasteboard) -> Data? {
        switch baseMIMEType(mime) {
        case "text/plain":
            guard supportsUTF8Charset(mime) else { return nil }
            return opinionatedString(from: pasteboard).map { Data($0.utf8) }
        case "text/uri-list":
            let urls = fileURLs(from: pasteboard)
            guard !urls.isEmpty else { return nil }
            return Data(urls.map { $0.absoluteString + "\r\n" }.joined().utf8)
        default:
            return pasteboard.data(forType: pasteboardType(for: mime))
        }
    }

    private static func availableMIMETypes(from pasteboard: NSPasteboard) -> [String] {
        let types = pasteboard.types ?? []
        let mimeType: (NSPasteboard.PasteboardType) -> String? = { type in
            guard let mime = UTType(type.rawValue)?.preferredMIMEType else { return nil }
            return mime == "text/plain;charset=utf-8" ? "text/plain" : mime
        }
        let hasFileURL = types.contains(.fileURL)
        let hasPlainText = hasFileURL || types.contains { mimeType($0) == "text/plain" }
        var result: [String] = []
        var seen = Set<String>()
        if hasPlainText {
            result.append("text/plain")
            seen.insert("text/plain")
        }
        if hasFileURL {
            result.append("text/uri-list")
            seen.insert("text/uri-list")
        }
        for type in types {
            guard let mime = mimeType(type), seen.insert(mime).inserted else { continue }
            result.append(mime)
        }
        return result
    }

    static func canPasteFromGeneralPasteboard() -> Bool {
        !availableMIMETypes(from: .general).isEmpty
    }

    private static func writeClipboardContents(_ contents: [ClipboardContent], to pasteboard: NSPasteboard) {
        let types = contents.map { pasteboardType(for: $0.mime) }
        pasteboard.declareTypes(types, owner: nil)
        for item in contents {
            let type = pasteboardType(for: item.mime)
            if type == .string, let string = String(data: item.data, encoding: .utf8) {
                pasteboard.setString(string, forType: type)
            } else {
                pasteboard.setData(item.data, forType: type)
            }
        }
    }

    private static func completeClipboardRequest(
        _ surface: ghostty_surface_t,
        contents: [ClipboardContent],
        available: [String],
        state: UnsafeMutableRawPointer?,
        confirmed: Bool = false,
        remember: Bool = false
    ) {
        var strings: [UnsafeMutablePointer<CChar>] = []
        var dataPointers: [UnsafeMutableRawPointer] = []
        defer {
            strings.forEach { free($0) }
            dataPointers.forEach { $0.deallocate() }
        }

        var cContents: [ghostty_clipboard_content_s] = []
        for content in contents {
            guard let mime = strdup(content.mime) else { continue }
            strings.append(mime)
            let data = UnsafeMutableRawPointer.allocate(byteCount: max(content.data.count, 1), alignment: 1)
            dataPointers.append(data)
            content.data.withUnsafeBytes { source in
                if let base = source.baseAddress { data.copyMemory(from: base, byteCount: source.count) }
            }
            cContents.append(.init(mime: mime, data: data.assumingMemoryBound(to: CChar.self), len: content.data.count))
        }
        let cAvailable: [UnsafePointer<CChar>?] = available.compactMap { value in
            guard let pointer = strdup(value) else { return nil }
            strings.append(pointer)
            return UnsafePointer(pointer)
        }
        cContents.withUnsafeBufferPointer { contentsBuffer in
            cAvailable.withUnsafeBufferPointer { availableBuffer in
                var completion = ghostty_clipboard_complete_s(
                    contents: contentsBuffer.baseAddress,
                    contents_len: contentsBuffer.count,
                    available: availableBuffer.baseAddress,
                    available_len: availableBuffer.count,
                    confirmed: confirmed,
                    remember: remember
                )
                ghostty_surface_complete_clipboard_request(surface, &completion, state)
            }
        }
    }

    private static func requestMessage(_ request: ghostty_clipboard_request_e) -> String {
        switch request {
        case GHOSTTY_CLIPBOARD_REQUEST_PASTE:
            "Pasting this text may execute multiple commands."
        case GHOSTTY_CLIPBOARD_REQUEST_OSC_52_READ, GHOSTTY_CLIPBOARD_REQUEST_KITTY_READ:
            "A terminal program wants to read your clipboard."
        case GHOSTTY_CLIPBOARD_REQUEST_OSC_52_WRITE, GHOSTTY_CLIPBOARD_REQUEST_KITTY_WRITE:
            "A terminal program wants to write to your clipboard."
        default:
            "A terminal program requested clipboard access."
        }
    }

    private static func presentClipboardRequest(
        _ request: ClipboardConfirmationRequest,
        for surface: GhosttySurfaceView
    ) {
        DispatchQueue.main.async { [weak surface] in
            MainActor.assumeIsolated {
                guard let surface, surface.pendingClipboardRequest === request else { return }
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Allow Clipboard Access?"
                alert.informativeText = request.message
                if let image = request.previewImage {
                    let imageView = NSImageView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
                    imageView.image = image
                    imageView.imageScaling = .scaleProportionallyDown
                    alert.accessoryView = imageView
                } else if !request.details.isEmpty {
                    alert.accessoryView = makeClipboardDetailsView(request.details)
                }
                alert.addButton(withTitle: "Cancel")
                alert.addButton(withTitle: "Allow")
                if request.canRemember { alert.showsSuppressionButton = true }
                guard surface.installClipboardAlert(alert, for: request) else { return }
                let completion: (NSApplication.ModalResponse) -> Void = {
                    [weak surface, weak alert] response in
                    guard let surface else { return }
                    let remember = alert?.suppressionButton?.state == .on
                    surface.resolveClipboardRequest(
                        request,
                        confirmed: response == .alertSecondButtonReturn,
                        remember: remember
                    )
                }
                if let window = surface.window {
                    alert.beginSheetModal(for: window, completionHandler: completion)
                } else {
                    completion(alert.runModal())
                }
            }
        }
    }

    @MainActor
    private static func makeClipboardDetailsView(_ details: String) -> NSView {
        let width: CGFloat = 420
        let padX: CGFloat = 10
        let padY: CGFloat = 8
        let maxHeight: CGFloat = 160

        let text = NSTextView(usingTextLayoutManager: false)
        text.frame = NSRect(x: 0, y: 0, width: width, height: maxHeight)
        text.drawsBackground = false
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = false
        text.isHorizontallyResizable = false
        text.isVerticallyResizable = true
        text.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize + 1, weight: .regular)
        text.textColor = .labelColor
        text.textContainerInset = NSSize(width: padX, height: padY)
        text.textContainer?.lineFragmentPadding = 0
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.containerSize = NSSize(
            width: width - padX * 2,
            height: .greatestFiniteMagnitude
        )
        text.string = details
        if let tc = text.textContainer {
            text.layoutManager?.ensureLayout(for: tc)
        }
        let usedHeight = text.textContainer.flatMap { text.layoutManager?.usedRect(for: $0).height } ?? 20
        let contentHeight = ceil(usedHeight + padY * 2)
        let boxHeight = min(maxHeight, max(36, contentHeight))

        text.frame = NSRect(x: 0, y: 0, width: width, height: max(boxHeight, contentHeight))

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: boxHeight))
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = contentHeight > maxHeight
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.autoresizingMask = [.width, .height]
        scroll.documentView = text

        let box = NSBox(frame: NSRect(x: 0, y: 0, width: width, height: boxHeight))
        box.boxType = .custom
        box.titlePosition = .noTitle
        box.cornerRadius = 8
        box.borderWidth = 1
        box.borderColor = .separatorColor
        box.fillColor = NSColor.labelColor.withAlphaComponent(0.05)
        box.contentViewMargins = .zero
        box.contentView?.addSubview(scroll)
        return box
    }
}

