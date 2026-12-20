import Foundation

nonisolated struct SwarmServer: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let addrs: [String]

    var peerHost: MuxPeerHost {
        MuxPeerHost(id: id, name: name, addrs: addrs, sshHost: nil)
    }
}

nonisolated struct SwarmStatus: Decodable, Equatable, Sendable {
    let stale: Bool
    let swarm_id: String
    let epoch: UInt64
    let self_id: String
    let servers: [SwarmServer]
}

nonisolated enum SwarmState: Decodable, Equatable, Sendable {
    case unjoined
    case joined(SwarmStatus)

    private enum CodingKeys: String, CodingKey {
        case enabled
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let enabled = try container.decode(Bool.self, forKey: .enabled)
        if !enabled {
            self = .unjoined
            return
        }
        let status = try SwarmStatus(from: decoder)
        self = .joined(status)
    }
}

nonisolated enum CtermNetError: LocalizedError, Equatable, Sendable {
    case invalidCode(String)
    case denied(String)
    case unreachable(String)
    case cancelled
    case io(String)

    var errorDescription: String? {
        switch self {
        case .invalidCode(let msg): msg.isEmpty ? "Invalid pairing code." : msg
        case .denied(let msg): msg.isEmpty ? "Access denied by swarm." : msg
        case .unreachable(let msg): msg.isEmpty ? "Host or relay is unreachable." : msg
        case .cancelled: "Operation cancelled."
        case .io(let msg): msg.isEmpty ? "Internal transport error." : msg
        }
    }

    static func from(code: Int32, message: String) -> CtermNetError {
        switch code {
        case CTERM_NET_ERR_INVALID: .invalidCode(message)
        case CTERM_NET_ERR_DENIED: .denied(message)
        case CTERM_NET_ERR_UNREACHABLE: .unreachable(message)
        case CTERM_NET_ERR_CANCELLED: .cancelled
        default: .io(message)
        }
    }
}

nonisolated struct CtermNetDialHandle: Sendable {
    let socketFD: Int32
    let handleID: UInt64
}

nonisolated enum CtermNetBridge {
    private static let waitQueue = DispatchQueue(
        label: "com.cmlad.cterm.ios.net.wait",
        qos: .userInitiated,
        attributes: .concurrent
    )

    static func stateDirectoryURL() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        var remote = base.appendingPathComponent("cterm/remote", isDirectory: true)
        try FileManager.default.createDirectory(
            at: remote,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: remote.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? remote.setResourceValues(values)
        return remote
    }

    static func fingerprintPrefix(nodeID: String) -> String {
        String(nodeID.prefix(16))
    }

    static func nodeID(stateDir: URL? = nil) throws -> String {
        let dir = try stateDir ?? stateDirectoryURL()
        var outID: UnsafeMutablePointer<CChar>?
        var outErr: UnsafeMutablePointer<CChar>?
        let rc = dir.path.withCString { cDir in
            cterm_net_node_id(cDir, &outID, &outErr)
        }
        defer {
            if let outID { cterm_net_string_free(outID) }
            if let outErr { cterm_net_string_free(outErr) }
        }
        guard rc == CTERM_NET_OK, let outID else {
            let msg = outErr.map { String(cString: $0) } ?? ""
            throw CtermNetError.from(code: rc, message: msg)
        }
        return String(cString: outID)
    }

    static func swarmState(
        refresh: Bool,
        timeoutMs: UInt64 = 10_000,
        stateDir: URL? = nil
    ) async throws -> SwarmState {
        let dir = try stateDir ?? stateDirectoryURL()
        var opID: UInt64 = 0
        var startErr: UnsafeMutablePointer<CChar>?
        let startRC = dir.path.withCString { cDir in
            cterm_net_start_status(cDir, refresh ? 1 : 0, timeoutMs, &opID, &startErr)
        }
        if let startErr {
            let msg = String(cString: startErr)
            cterm_net_string_free(startErr)
            if startRC != CTERM_NET_OK {
                throw CtermNetError.from(code: startRC, message: msg)
            }
        } else if startRC != CTERM_NET_OK {
            throw CtermNetError.from(code: startRC, message: "")
        }

        let json = try await waitOp(opID)
        return try JSONDecoder().decode(SwarmState.self, from: Data(json.utf8))
    }

    static func joinSwarm(
        code: String,
        label: String,
        stateDir: URL? = nil
    ) async throws -> SwarmStatus {
        let dir = try stateDir ?? stateDirectoryURL()
        var opID: UInt64 = 0
        var startErr: UnsafeMutablePointer<CChar>?
        let startRC = dir.path.withCString { cDir in
            code.withCString { cCode in
                label.withCString { cLabel in
                    cterm_net_start_join(cDir, cCode, cLabel, 0, &opID, &startErr)
                }
            }
        }
        if let startErr {
            let msg = String(cString: startErr)
            cterm_net_string_free(startErr)
            if startRC != CTERM_NET_OK {
                throw CtermNetError.from(code: startRC, message: msg)
            }
        } else if startRC != CTERM_NET_OK {
            throw CtermNetError.from(code: startRC, message: "")
        }

        do {
            let json = try await waitOp(opID)
            let state = try JSONDecoder().decode(SwarmState.self, from: Data(json.utf8))
            switch state {
            case .joined(let status):
                return status
            case .unjoined:
                throw CtermNetError.io("Join succeeded but swarm state remained disabled.")
            }
        } catch CtermNetError.cancelled {
            // Reconcile late cancellation in an uncancelled detached task so the local status check
            // is not immediately cancelled by the parent join task's cancellation state.
            let local = await Task.detached(priority: .userInitiated) {
                try? await CtermNetBridge.swarmState(refresh: false, stateDir: dir)
            }.value
            if case .joined(let status) = local {
                return status
            }
            throw CtermNetError.cancelled
        }
    }

    static func dialMux(
        host: MuxPeerHost,
        timeoutMs: UInt64 = 15_000,
        stateDir: URL? = nil
    ) throws -> CtermNetDialHandle {
        let dir = try stateDir ?? stateDirectoryURL()
        let addrsData = try JSONEncoder().encode(host.addrs)
        let addrsJSON = String(decoding: addrsData, as: UTF8.self)
        var fd: Int32 = -1
        var handleID: UInt64 = 0
        var outErr: UnsafeMutablePointer<CChar>?
        let rc = dir.path.withCString { cDir in
            host.id.withCString { cHost in
                addrsJSON.withCString { cAddrs in
                    cterm_net_start_dial(cDir, cHost, cAddrs, timeoutMs, &fd, &handleID, &outErr)
                }
            }
        }
        defer {
            if let outErr { cterm_net_string_free(outErr) }
        }
        guard rc == CTERM_NET_OK, fd >= 0 else {
            let msg = outErr.map { String(cString: $0) } ?? ""
            throw CtermNetError.from(code: rc, message: msg)
        }
        return CtermNetDialHandle(socketFD: fd, handleID: handleID)
    }

    static func cancel(_ handleID: UInt64) {
        cterm_net_cancel_op(handleID)
    }

    static func takeDialError(_ handleID: UInt64) -> (denied: Bool, message: String)? {
        var code: Int32 = 0
        var outErr: UnsafeMutablePointer<CChar>?
        let present = cterm_net_dial_take_error(handleID, &code, &outErr)
        defer {
            if let outErr { cterm_net_string_free(outErr) }
        }
        guard present != 0 else { return nil }
        let msg = outErr.map { String(cString: $0) } ?? ""
        return (denied: code == CTERM_NET_ERR_DENIED, message: msg)
    }

    private static func waitOp(_ opID: UInt64) async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waitQueue.async {
                    var outJSON: UnsafeMutablePointer<CChar>?
                    var outErr: UnsafeMutablePointer<CChar>?
                    let rc = cterm_net_wait_op(opID, &outJSON, &outErr)
                    defer {
                        if let outJSON { cterm_net_string_free(outJSON) }
                        if let outErr { cterm_net_string_free(outErr) }
                    }
                    if rc == CTERM_NET_OK, let outJSON {
                        continuation.resume(returning: String(cString: outJSON))
                    } else {
                        let msg = outErr.map { String(cString: $0) } ?? ""
                        continuation.resume(throwing: CtermNetError.from(code: rc, message: msg))
                    }
                }
            }
        } onCancel: {
            cterm_net_cancel_op(opID)
        }
    }
}
