import AppKit
import CoreGraphics
import Darwin
import Foundation

/// Parsed launch flags/env for autonomous testing & headless automation.
nonisolated struct ControlLaunchConfig: Sendable, Equatable {
    let controlSocketPath: String?
    let noActivate: Bool

    static func parse(
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ControlLaunchConfig {
        var controlSocket: String?
        var noActivate = false

        var i = 1
        while i < arguments.count {
            let arg = arguments[i]
            if arg == "--control-socket", i + 1 < arguments.count {
                let candidate = arguments[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty {
                    controlSocket = candidate
                }
                i += 2
                continue
            }
            if arg.hasPrefix("--control-socket=") {
                let candidate = String(arg.dropFirst("--control-socket=".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty {
                    controlSocket = candidate
                }
                i += 1
                continue
            }
            if arg == "--no-activate" {
                noActivate = true
                i += 1
                continue
            }
            i += 1
        }

        if controlSocket == nil,
           let envPath = environment["CTERM_CONTROL_SOCKET"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envPath.isEmpty {
            controlSocket = envPath
        }
        if !noActivate, let envNoActivate = environment["CTERM_NO_ACTIVATE"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            if envNoActivate == "1" || envNoActivate == "true" || envNoActivate == "yes" {
                noActivate = true
            }
        }

        return ControlLaunchConfig(controlSocketPath: controlSocket, noActivate: noActivate)
    }
}

/// Newline-delimited JSON (NDJSON) Unix-domain socket server for driving and inspecting `cterm.app`
/// during autonomous E2E tests. Only started when `--control-socket` or `CTERM_CONTROL_SOCKET` is set.
nonisolated final class ControlServer: @unchecked Sendable {
    enum ServerError: LocalizedError {
        case socketPathTooLong(String)
        case syscallFailed(String, Int32)

        var errorDescription: String? {
            switch self {
            case .socketPathTooLong(let path):
                return "Control socket path is too long: \(path)"
            case .syscallFailed(let name, let code):
                return "Control socket \(name) failed: \(String(cString: strerror(code)))"
            }
        }
    }

    static let maxLineBytes = 8 * 1024 * 1024

    let socketPath: String
    private static let queueKey = DispatchSpecificKey<UInt8>()
    private let queue: DispatchQueue
    private let handler: @MainActor @Sendable ([String: Any]) async -> [String: Any]
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var clients: [Int32: ClientConnection] = [:]

    private final class ClientConnection: @unchecked Sendable {
        let fd: Int32
        let readSource: DispatchSourceRead
        var buffer = Data()
        var pendingLines: [Data] = []
        var processing = false
        var eofReceived = false
        var closed = false

        init(fd: Int32, readSource: DispatchSourceRead) {
            self.fd = fd
            self.readSource = readSource
        }
    }

    init(
        socketPath: String,
        handler: @escaping @MainActor @Sendable ([String: Any]) async -> [String: Any]
    ) {
        let q = DispatchQueue(label: "com.cmlad.cterm.control-server")
        q.setSpecific(key: Self.queueKey, value: 1)
        self.queue = q
        self.socketPath = socketPath
        self.handler = handler
    }

    deinit {
        stop()
    }

    func start() throws {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            throw ServerError.socketPathTooLong(socketPath)
        }

        let parent = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        unlink(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ServerError.syscallFailed("socket", errno) }
        Self.configureFD(fd)

        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { dst in
                for (i, b) in pathBytes.enumerated() { dst[i] = b }
            }
        }
        let addrLen = socklen_t(MemoryLayout<sa_family_t>.size + pathBytes.count)
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, addrLen)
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

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingClients()
        }
        source.setCancelHandler {
            close(fd)
        }
        queue.sync {
            self.listenFD = fd
            self.acceptSource = source
        }
        source.resume()
    }

    func stop() {
        let tearDown = {
            if let source = self.acceptSource {
                self.acceptSource = nil
                self.listenFD = -1
                source.cancel()
            } else if self.listenFD >= 0 {
                close(self.listenFD)
                self.listenFD = -1
            }
            for (_, client) in self.clients where !client.closed {
                client.closed = true
                client.readSource.cancel()
            }
            self.clients.removeAll()
            unlink(self.socketPath)
        }
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            tearDown()
        } else {
            queue.sync(execute: tearDown)
        }
    }

    private func acceptPendingClients() {
        guard listenFD >= 0 else { return }
        while true {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { break }
                break
            }
            Self.configureFD(clientFD)
            let readSource = DispatchSource.makeReadSource(fileDescriptor: clientFD, queue: queue)
            let conn = ClientConnection(fd: clientFD, readSource: readSource)
            clients[clientFD] = conn
            readSource.setEventHandler { [weak self, weak conn] in
                guard let self, let conn else { return }
                self.readFromClient(conn)
            }
            readSource.setCancelHandler {
                close(clientFD)
            }
            readSource.resume()
        }
    }

    private func readFromClient(_ conn: ClientConnection) {
        guard !conn.closed else { return }
        var temp = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = Darwin.read(conn.fd, &temp, temp.count)
            if n > 0 {
                conn.buffer.append(temp, count: n)
                if conn.buffer.count > Self.maxLineBytes {
                    sendResponse(["ok": false, "error": "request exceeds max size"], to: conn)
                    closeClient(conn)
                    return
                }
            } else if n == 0 {
                conn.eofReceived = true
                break
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                if errno == EINTR { continue }
                closeClient(conn)
                return
            }
        }

        // Split complete newline-delimited lines.
        while let nlIndex = conn.buffer.firstIndex(of: 0x0A) {
            let line = Data(conn.buffer[..<nlIndex])
            conn.buffer.removeSubrange(...nlIndex)
            if !line.isEmpty {
                conn.pendingLines.append(line)
            }
        }
        // If client closed write half without a trailing newline, process remaining bytes as one request.
        if conn.eofReceived, !conn.buffer.isEmpty {
            let line = conn.buffer
            conn.buffer.removeAll(keepingCapacity: false)
            conn.pendingLines.append(line)
        }

        pumpClient(conn)
    }

    private func pumpClient(_ conn: ClientConnection) {
        guard !conn.closed, !conn.processing else { return }
        guard !conn.pendingLines.isEmpty else {
            if conn.eofReceived {
                closeClient(conn)
            }
            return
        }
        let line = conn.pendingLines.removeFirst()
        conn.processing = true

        guard let rawObj = try? JSONSerialization.jsonObject(with: line, options: []),
              let dict = rawObj as? [String: Any] else {
            sendResponse(["ok": false, "error": "invalid JSON object"], to: conn)
            conn.processing = false
            pumpClient(conn)
            return
        }

        let handler = self.handler
        // Serialize dictionary to Data across actor boundary for Swift 6 Sendable safety.
        let payloadData = (try? JSONSerialization.data(withJSONObject: dict, options: [])) ?? Data("{}".utf8)
        let shouldCloseAfter = (dict["close"] as? Bool) == true

        Task { @MainActor [weak self, weak conn] in
            let decoded = (try? JSONSerialization.jsonObject(with: payloadData, options: [])) as? [String: Any] ?? [:]
            let reply = await handler(decoded)
            let replyData = (try? JSONSerialization.data(withJSONObject: reply, options: []))
                ?? Data(#"{"ok":false,"error":"failed to encode reply"}"#.utf8)
            guard let server = self, let connection = conn else { return }
            server.queue.async {
                guard !connection.closed else { return }
                var framed = replyData
                framed.append(0x0A)
                Self.writeAll(framed, to: connection.fd)
                connection.processing = false
                if shouldCloseAfter {
                    server.closeClient(connection)
                } else {
                    server.pumpClient(connection)
                }
            }
        }

    }

    private func sendResponse(_ object: [String: Any], to conn: ClientConnection) {
        guard !conn.closed else { return }
        var data = (try? JSONSerialization.data(withJSONObject: object, options: []))
            ?? Data(#"{"ok":false,"error":"encode error"}"#.utf8)
        data.append(0x0A)
        Self.writeAll(data, to: conn.fd)
    }

    private func closeClient(_ conn: ClientConnection) {
        guard !conn.closed else { return }
        conn.closed = true
        clients.removeValue(forKey: conn.fd)
        conn.readSource.cancel()
    }

    private static func configureFD(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    }

    private static func writeAll(_ data: Data, to fd: Int32) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
                    usleep(1_000)
                } else {
                    break
                }
            }
        }
    }
}

// MARK: - Deterministic View & Window Snapshot Capture

@MainActor
enum ViewSnapshotter {
    enum SnapshotError: LocalizedError {
        case emptyBounds
        case bitmapCreationFailed
        case pngEncodingFailed

        var errorDescription: String? {
            switch self {
            case .emptyBounds: return "Target view has zero bounds"
            case .bitmapCreationFailed: return "Failed to allocate bitmap image representation"
            case .pngEncodingFailed: return "Failed to encode PNG data"
            }
        }
    }

    static func captureBitmap(
        _ view: NSView,
        scale: CGFloat = 2.0
    ) throws -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0 else {
            throw SnapshotError.emptyBounds
        }
        let clampedScale = max(1.0, min(scale, 3.0))
        let pixelWidth = max(1, Int((bounds.width * clampedScale).rounded()))
        let pixelHeight = max(1, Int((bounds.height * clampedScale).rounded()))

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelWidth,
            pixelsHigh: pixelHeight,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            throw SnapshotError.bitmapCreationFailed
        }
        rep.size = bounds.size

        // Paint opaque dark backdrop first so layer-backed views without opaque backgrounds composite predictably.
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            NSColor.black.setFill()
            NSBezierPath.fill(NSRect(origin: .zero, size: bounds.size))
        }
        NSGraphicsContext.restoreGraphicsState()

        var temporarilyHidden: [TabHostView] = []
        func collectInactiveHosts(_ current: NSView) {
            if let host = current as? TabHostView, !host.isTabActive, !host.isHidden {
                temporarilyHidden.append(host)
                return
            }
            for sub in current.subviews {
                collectInactiveHosts(sub)
            }
        }
        collectInactiveHosts(view)
        for host in temporarilyHidden { host.isHidden = true }
        defer {
            for host in temporarilyHidden { host.isHidden = false }
        }
        view.cacheDisplay(in: bounds, to: rep)
        return rep
    }

    @discardableResult
    static func writeBitmap(
        _ rep: NSBitmapImageRep,
        to url: URL
    ) throws -> (width: Int, height: Int) {
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw SnapshotError.pngEncodingFailed
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try png.write(to: url, options: .atomic)
        return (rep.pixelsWide, rep.pixelsHigh)
    }

    @discardableResult
    static func renderView(
        _ view: NSView,
        to url: URL,
        scale: CGFloat = 2.0
    ) throws -> (width: Int, height: Int) {
        let rep = try captureBitmap(view, scale: scale)
        return try writeBitmap(rep, to: url)
    }

    @discardableResult
    static func renderWindow(
        _ window: NSWindow,
        mode: String = "auto",
        to url: URL,
        scale: CGFloat = 2.0
    ) throws -> (width: Int, height: Int, method: String) {
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        if mode == "screencapture", window.windowNumber > 0 {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            proc.arguments = ["-l", "\(window.windowNumber)", "-o", "-x", url.path]
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            if (try? proc.run()) != nil {
                proc.waitUntilExit()
                if proc.terminationStatus == 0,
                   let data = try? Data(contentsOf: url),
                   let rep = NSBitmapImageRep(data: data),
                   rep.pixelsWide > 0, rep.pixelsHigh > 0 {
                    return (rep.pixelsWide, rep.pixelsHigh, "screencapture")
                }
            }
        }

        let targetView: NSView? = (mode == "content")
            ? window.contentView
            : (window.contentView?.superview ?? window.contentView)
        guard let targetView else {
            throw SnapshotError.emptyBounds
        }
        let dims = try renderView(targetView, to: url, scale: scale)
        let method = (mode == "window") ? "window" : "view"
        return (dims.width, dims.height, method)
    }
}

// MARK: - Layout Invariant Audit

@MainActor
struct ViewLayoutAuditResult: Sendable {
    let totalViews: Int
    let visibleViews: Int
    let invalidFrames: [String]
    let zeroSizeVisibleTexts: [String]
    let zeroSizeVisibleControls: [String]
    let clippedVisibleTexts: [String]
    let horizontalOverflows: [String]
    let siblingOverlaps: [String]
    let singleLineMultilineVoids: [String]

    var isClean: Bool {
        invalidFrames.isEmpty
            && zeroSizeVisibleTexts.isEmpty
            && zeroSizeVisibleControls.isEmpty
            && clippedVisibleTexts.isEmpty
            && horizontalOverflows.isEmpty
            && siblingOverlaps.isEmpty
            && singleLineMultilineVoids.isEmpty
    }

    func toDictionary() -> [String: Any] {
        [
            "clean": isClean,
            "total_views": totalViews,
            "visible_views": visibleViews,
            "invalid_frames": invalidFrames,
            "zero_size_visible_texts": zeroSizeVisibleTexts,
            "zero_size_visible_controls": zeroSizeVisibleControls,
            "clipped_visible_texts": clippedVisibleTexts,
            "horizontal_overflows": horizontalOverflows,
            "sibling_overlaps": siblingOverlaps,
            "single_line_multiline_voids": singleLineMultilineVoids,
        ]
    }
}

@MainActor
enum ViewLayoutAudit {
    static let horizontalScrollExemptIdentifier = "tsp.horizontal-scroll"

    static func audit(_ root: NSView, overflowTolerance: CGFloat = 4.0) -> ViewLayoutAuditResult {
        root.layoutSubtreeIfNeeded()
        var total = 0
        var visible = 0
        var invalidFrames: [String] = []
        var zeroTexts: [String] = []
        var zeroControls: [String] = []
        var clippedTexts: [String] = []
        var overflows: [String] = []
        var siblingOverlaps: [String] = []
        var singleLineVoids: [String] = []

        func describe(_ v: NSView) -> String {
            let name = String(describing: type(of: v))
            let idSuffix = v.identifier.map { "[\($0.rawValue)]" } ?? ""
            let f = v.frame
            return "\(name)\(idSuffix)(x:\(Int(f.origin.x)),y:\(Int(f.origin.y)),w:\(Int(f.width)),h:\(Int(f.height)))"
        }

        func walk(_ view: NSView, boundsRef: NSView, skipHorizontal: Bool) {
            total += 1
            if view.isHidden || view.alphaValue <= 0.001 || view.layer?.isHidden == true { return }
            // Skip AppKit internal scrollers/scrollview chrome internals when auditing content.
            if view is NSScroller || NSStringFromClass(type(of: view)).hasPrefix("_NSScrollView") { return }
            visible += 1

            let f = view.frame
            if !f.origin.x.isFinite || !f.origin.y.isFinite
                || !f.size.width.isFinite || !f.size.height.isFinite
                || f.size.width < 0 || f.size.height < 0 {
                invalidFrames.append(describe(view))
            }

            if let tf = view as? NSTextField {
                let trimmed = tf.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    if f.size.width <= 0.5 || f.size.height <= 0.5 {
                        zeroTexts.append("\(describe(view)) text=\"\(trimmed.prefix(30))\"")
                    } else if !tf.isEditable,
                              (tf.usesSingleLineMode || tf.maximumNumberOfLines == 1),
                              (tf.stringValue.contains("\n") || tf.stringValue.contains("\r")) {
                        singleLineVoids.append("\(describe(view)) single-line text contains newline: \"\(trimmed.prefix(30))\"")
                    } else if !tf.isEditable,
                              !tf.usesSingleLineMode,
                              tf.maximumNumberOfLines == 0,
                              tf.lineBreakMode == .byWordWrapping,
                              tf.cell?.wraps == true,
                              f.size.width > 12 {
                        let needed = tf.cell?.cellSize(
                            forBounds: NSRect(x: 0, y: 0, width: f.size.width, height: 100_000)
                        ).height ?? 0
                        if needed > f.size.height + 6.0 {
                            clippedTexts.append(
                                "\(describe(view)) neededH=\(Int(needed.rounded())) actualH=\(Int(f.size.height.rounded())) text=\"\(trimmed.prefix(30))\""
                            )
                        }
                    } else if !tf.isEditable, f.size.width > 12 {
                        let needed = tf.cell?.cellSize(
                            forBounds: NSRect(x: 0, y: 0, width: 100_000, height: 100_000)
                        ).height ?? 0
                        if needed > f.size.height + 3.5 {
                            clippedTexts.append(
                                "\(describe(view)) neededH=\(Int(needed.rounded())) actualH=\(Int(f.size.height.rounded())) text=\"\(trimmed.prefix(30))\""
                            )
                        }
                    }
                }
            } else if let tv = view as? NSTextView {
                let trimmed = tv.string.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && (f.size.width <= 0.5 || f.size.height <= 0.5) {
                    zeroTexts.append("\(describe(view)) text=\"\(trimmed.prefix(30))\"")
                }
            } else if let iv = view as? NSImageView {
                if iv.image != nil && (f.size.width <= 0.5 || f.size.height <= 0.5) {
                    zeroControls.append(describe(view))
                }
            } else if let btn = view as? NSButton {
                let hasContent = !btn.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || btn.image != nil
                if hasContent && (f.size.width <= 0.5 || f.size.height <= 0.5) {
                    zeroControls.append("\(describe(view)) title=\"\(btn.title.prefix(24))\"")
                }
            } else if let tbl = view as? NSTableView {
                if tbl.numberOfRows > 0 && (f.size.width <= 0.5 || f.size.height <= 0.5) {
                    zeroControls.append("\(describe(view)) rows=\(tbl.numberOfRows)")
                }
            }

            // Audit horizontal bounds against the enclosing bounding container (either root or a vertical-only NSClipView).
            if !skipHorizontal, view !== root, view !== boundsRef, f.width > 0, f.height > 0 {
                let inRef = view.convert(view.bounds, to: boundsRef)
                if inRef.maxX > boundsRef.bounds.maxX + overflowTolerance
                    || inRef.minX < boundsRef.bounds.minX - overflowTolerance {
                    overflows.append(
                        "\(describe(view)) inRefX=[\(Int(inRef.minX))..\(Int(inRef.maxX))] refW=\(Int(boundsRef.bounds.width))"
                    )
                }
            }

            var nextBoundsRef = boundsRef
            var nextSkipHorizontal = skipHorizontal
            if let sv = view as? NSScrollView {
                if sv.hasHorizontalScroller || sv.identifier?.rawValue == horizontalScrollExemptIdentifier {
                    nextSkipHorizontal = true
                } else {
                    nextBoundsRef = sv.contentView
                    nextSkipHorizontal = false
                }
            }

            // Check sibling overlap & trailing overflow inside visible NSStackViews.
            if let stack = view as? NSStackView, !nextSkipHorizontal, stack.bounds.width > 1, stack.bounds.height > 1 {
                let visibleArranged = stack.arrangedSubviews.filter { sub in
                    !sub.isHidden && sub.alphaValue > 0.001 && sub.layer?.isHidden != true
                        && sub.frame.width > 0.5 && sub.frame.height > 0.5
                }
                if stack.orientation == .horizontal {
                    var prevMaxX: CGFloat?
                    var prevDesc = ""
                    for sub in visibleArranged {
                        let r = sub.convert(sub.bounds, to: stack)
                        if let prev = prevMaxX, r.minX < prev - 1.5 {
                            siblingOverlaps.append("\(prevDesc) overlaps \(describe(sub)) in \(describe(stack))")
                        }
                        if r.maxX > stack.bounds.maxX + overflowTolerance {
                            siblingOverlaps.append("\(describe(sub)) overflows \(describe(stack)) trailing by \(Int((r.maxX - stack.bounds.maxX).rounded()))pt")
                        }
                        prevMaxX = r.maxX
                        prevDesc = describe(sub)
                    }
                }
            }

            for sub in view.subviews {
                walk(sub, boundsRef: nextBoundsRef, skipHorizontal: nextSkipHorizontal)
            }
        }

        walk(root, boundsRef: root, skipHorizontal: false)
        return ViewLayoutAuditResult(
            totalViews: total,
            visibleViews: visible,
            invalidFrames: invalidFrames,
            zeroSizeVisibleTexts: zeroTexts,
            zeroSizeVisibleControls: zeroControls,
            clippedVisibleTexts: clippedTexts,
            horizontalOverflows: overflows,
            siblingOverlaps: siblingOverlaps,
            singleLineMultilineVoids: singleLineVoids
        )
    }
}

// MARK: - View Hierarchy Inspection & Node Lookup

@MainActor
enum ViewTreeDumper {
    static func dump(_ root: NSView, maxDepth: Int = 8) -> [String: Any] {
        root.layoutSubtreeIfNeeded()
        let rootH = root.bounds.height

        func serialize(_ view: NSView, depth: Int) -> [String: Any] {
            let rectInRoot = view.convert(view.bounds, to: root)
            let topLeftY = root.isFlipped ? rectInRoot.origin.y : (rootH - rectInRoot.maxY)
            var node: [String: Any] = [
                "class": String(describing: type(of: view)),
                "hidden": view.isHidden,
                "alpha": Double(view.alphaValue),
                "frame": [
                    "x": Double(rectInRoot.origin.x.rounded()),
                    "y": Double(topLeftY.rounded()),
                    "w": Double(rectInRoot.size.width.rounded()),
                    "h": Double(rectInRoot.size.height.rounded()),
                ],
            ]
            if let id = view.identifier?.rawValue, !id.isEmpty {
                node["id"] = id
            }
            if let tf = view as? NSTextField, !tf.stringValue.isEmpty {
                node["text"] = String(tf.stringValue.prefix(80))
            } else if let tv = view as? NSTextView, !tv.string.isEmpty {
                node["text"] = String(tv.string.prefix(80))
            } else if let btn = view as? NSButton, !btn.title.isEmpty {
                node["text"] = String(btn.title.prefix(80))
            }
            if depth < maxDepth {
                let visibleChildren = view.subviews.filter { !$0.isHidden && $0.alphaValue > 0.001 && $0.layer?.isHidden != true }
                if !visibleChildren.isEmpty {
                    node["children"] = visibleChildren.map { serialize($0, depth: depth + 1) }
                }
            } else if !view.subviews.isEmpty {
                node["child_count"] = view.subviews.count
            }
            return node
        }

        return serialize(root, depth: 0)
    }

    static func findView(in root: NSView, identifier: String) -> NSView? {
        let prefixed = identifier.hasPrefix("tsp:") ? identifier : "tsp:\(identifier)"
        func walk(_ view: NSView) -> NSView? {
            if view !== root && (view.isHidden || view.layer?.isHidden == true) {
                return nil
            }
            if let id = view.identifier?.rawValue, id == identifier || id == prefixed {
                return view
            }
            for sub in view.subviews {
                if let match = walk(sub) {
                    return match
                }
            }
            return nil
        }
        return walk(root)
    }
}
