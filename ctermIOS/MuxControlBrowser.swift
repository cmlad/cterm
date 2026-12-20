import Darwin
import Foundation

nonisolated struct HostTabSummary: Identifiable, Equatable, Hashable, Sendable {
    let id: MuxTabID
    let windowID: MuxWindowID
    let title: String
    let paneIDs: [MuxPaneID]
    let focusedPaneID: MuxPaneID
}

nonisolated enum MuxControlBrowser {
    static func listWorkspace(
        host: MuxPeerHost,
        timeout: Duration = .seconds(15),
        stateDir: URL? = nil
    ) async throws -> [HostTabSummary] {
        let timeoutMs = UInt64(max(1_000, timeout.components.seconds * 1_000))
        let dial = try CtermNetBridge.dialMux(host: host, timeoutMs: timeoutMs, stateDir: stateDir)
        let exchange = ControlListExchange(
            host: host,
            fd: dial.socketFD,
            handleID: dial.handleID,
            timeoutSeconds: Double(timeoutMs) / 1_000.0
        )
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                exchange.start(continuation: continuation)
            }
        } onCancel: {
            exchange.cancel()
        }
    }

    static func projectTabs(
        manifest: MuxWorkspaceManifest,
        panes: [MuxPaneSummary]
    ) -> [HostTabSummary] {
        let paneByID = Dictionary(uniqueKeysWithValues: panes.map { ($0.paneID, $0) })
        var result: [HostTabSummary] = []
        for window in manifest.windows {
            for tab in window.tabs {
                let paneIDs = tab.root.paneIDs
                guard !paneIDs.isEmpty else { continue }
                let focused = paneIDs.contains(tab.focusedPaneID) ? tab.focusedPaneID : paneIDs[0]
                let focusedSummary = paneByID[focused]
                let custom = tab.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
                let title: String
                if let custom, !custom.isEmpty {
                    title = custom
                } else if let paneTitle = focusedSummary?.title.trimmingCharacters(in: .whitespacesAndNewlines),
                          !paneTitle.isEmpty {
                    title = paneTitle
                } else if let exe = focusedSummary?.executableBasename?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !exe.isEmpty {
                    title = exe
                } else {
                    title = "Terminal"
                }
                result.append(HostTabSummary(
                    id: tab.id,
                    windowID: window.id,
                    title: title,
                    paneIDs: paneIDs,
                    focusedPaneID: focused
                ))
            }
        }
        return result
    }
}

private nonisolated final class ControlListExchange: @unchecked Sendable {
    private enum Phase {
        case awaitingHello
        case awaitingAttach(UUID)
        case awaitingList(UUID)
        case finished
    }

    private let host: MuxPeerHost
    private var fd: Int32
    private let handleID: UInt64
    private let timeoutSeconds: Double
    private let queue = DispatchQueue(label: "com.cmlad.cterm.ios.control.browser")

    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var timer: DispatchSourceTimer?
    private var outbound = Data()
    private var decoder = MuxFrameDecoder()
    private var phase: Phase = .awaitingHello
    private var continuation: CheckedContinuation<[HostTabSummary], Error>?

    init(host: MuxPeerHost, fd: Int32, handleID: UInt64, timeoutSeconds: Double) {
        self.host = host
        self.fd = fd
        self.handleID = handleID
        self.timeoutSeconds = timeoutSeconds
    }

    func start(continuation: CheckedContinuation<[HostTabSummary], Error>) {
        queue.async { [weak self] in
            guard let self else {
                continuation.resume(throwing: CancellationError())
                return
            }
            if case .finished = self.phase {
                continuation.resume(throwing: CancellationError())
                return
            }
            self.continuation = continuation

            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + self.timeoutSeconds)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.finish(with: .failure(MuxPeerError.dialFailed(
                    host: self.host.name,
                    detail: "Timed out waiting for tab list."
                )))
            }
            self.timer = timer
            timer.resume()

            let read = DispatchSource.makeReadSource(fileDescriptor: self.fd, queue: self.queue)
            read.setEventHandler { [weak self] in self?.handleRead() }
            self.readSource = read
            read.resume()

            self.send(.clientHello(major: MuxProtocolVersion.major, capabilities: []))
        }
    }

    func cancel() {
        queue.async {
            self.finish(with: .failure(CancellationError()))
        }
    }

    private func send(_ message: MuxMessage) {
        do {
            let frame = try MuxFrameEncoder.control(message)
            outbound.append(frame)
            if writeSource == nil, fd >= 0 {
                let write = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
                write.setEventHandler { [weak self] in self?.handleWrite() }
                writeSource = write
                write.resume()
            }
        } catch {
            finish(with: .failure(error))
        }
    }

    private func handleWrite() {
        guard fd >= 0, !outbound.isEmpty else {
            writeSource?.cancel()
            writeSource = nil
            return
        }
        let sent = outbound.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
        if sent > 0 {
            outbound.removeFirst(sent)
        } else if sent < 0, errno != EAGAIN, errno != EWOULDBLOCK, errno != EINTR {
            failFromTransport(errno: errno)
            return
        }
        if outbound.isEmpty {
            writeSource?.cancel()
            writeSource = nil
        }
    }

    private func handleRead() {
        guard fd >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = recv(fd, &buf, buf.count, 0)
            if count > 0 {
                do {
                    let frames = try decoder.append(Data(buf.prefix(count)))
                    for frame in frames {
                        if case .finished = phase { return }
                        guard MuxFrameTag(rawValue: frame.tag) == .control else { continue }
                        let message = try MuxFrameEncoder.decodeControl(frame.payload)
                        handleMessage(message)
                    }
                } catch {
                    finish(with: .failure(error))
                    return
                }
                continue
            }
            if count == 0 {
                failFromTransport(errno: 0)
                return
            }
            if errno == EAGAIN || errno == EWOULDBLOCK { return }
            if errno == EINTR { continue }
            failFromTransport(errno: errno)
            return
        }
    }

    private func handleMessage(_ message: MuxMessage) {
        switch (phase, message) {
        case (.awaitingHello, .serverHello(let major, _, _, _)):
            guard major == MuxProtocolVersion.major else {
                finish(with: .failure(MuxProtocolError.malformedMessage(
                    "Protocol version mismatch: host speaks \(major), expected \(MuxProtocolVersion.major)."
                )))
                return
            }
            let attachID = UUID()
            phase = .awaitingAttach(attachID)
            send(.controlAttach(requestID: attachID))

        case (.awaitingAttach(let expected), .controlOk(let requestID, _)) where requestID == expected:
            let listID = UUID()
            phase = .awaitingList(listID)
            send(.controlList(requestID: listID))

        case (.awaitingAttach(let expected), .controlError(let requestID, let error)) where requestID == expected:
            finish(with: .failure(MuxPeerError.dialFailed(host: host.name, detail: error.message)))

        case (.awaitingList(let expected), .controlListResult(let requestID, let manifest, let panes)) where requestID == expected:
            let tabs = MuxControlBrowser.projectTabs(manifest: manifest, panes: panes)
            finish(with: .success(tabs))

        case (.awaitingList(let expected), .controlError(let requestID, let error)) where requestID == expected:
            finish(with: .failure(MuxPeerError.dialFailed(host: host.name, detail: error.message)))

        default:
            break
        }
    }

    private func failFromTransport(errno code: Int32) {
        if let dialErr = CtermNetBridge.takeDialError(handleID) {
            finish(with: .failure(MuxPeerError.dialFailed(host: host.name, detail: dialErr.message)))
            return
        }
        let detail = code != 0 ? String(cString: strerror(code)) : ""
        finish(with: .failure(MuxPeerError.dialFailed(host: host.name, detail: detail)))
    }

    private func finish(with result: Result<[HostTabSummary], Error>) {
        if case .finished = phase { return }
        phase = .finished
        timer?.cancel()
        timer = nil
        readSource?.cancel()
        readSource = nil
        writeSource?.cancel()
        writeSource = nil
        if fd >= 0 {
            close(fd)
            fd = -1
        }
        CtermNetBridge.cancel(handleID)
        let cont = continuation
        continuation = nil
        cont?.resume(with: result)
    }
}
