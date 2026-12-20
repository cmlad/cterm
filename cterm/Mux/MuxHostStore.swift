#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// A host paired for remote access, reached through `cterm-net dial` instead of SSH.
nonisolated struct MuxPeerHost: Equatable, Sendable, Codable {
    /// The host's node id: its public key, hex.
    let id: String
    /// The host's name from pairing, shown where an SSH host name would be.
    let name: String
    /// Direct addresses from pairing (`ip:port`), tried alongside the relay.
    let addrs: [String]
    /// The SSH host this Mac set the host up through (Linux servers): this Mac shares the host with
    /// every device it pairs, authorizing them there over SSH.
    var sshHost: String?
}

nonisolated struct MuxHostRegistry: Codable, Equatable, Sendable {
    var pairedHosts: [MuxPeerHost] = []
    var recentSshHosts: [String] = []
}

nonisolated enum MuxHostStore {
    private static let pairedHostsDefaultsKey = "PairedRemoteHosts"
    private static let recentHostsDefaultsKey = "RecentRemoteHosts"

    static func fileURL(stateDirectory: String) -> URL {
        URL(fileURLWithPath: stateDirectory, isDirectory: true).appendingPathComponent("hosts.json")
    }

    static func load(stateDirectory: String) throws -> MuxHostRegistry {
        let url = fileURL(stateDirectory: stateDirectory)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return MuxHostRegistry()
        } catch let error as POSIXError where error.code == .ENOENT {
            return MuxHostRegistry()
        } catch {
            let nsError = error as NSError
            if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT) {
                return MuxHostRegistry()
            }
            if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoSuchFileError {
                return MuxHostRegistry()
            }
            throw error
        }
        return try JSONDecoder().decode(MuxHostRegistry.self, from: data)
    }

    static func save(_ registry: MuxHostRegistry, stateDirectory: String) throws {
        try FileManager.default.createDirectory(
            atPath: stateDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try encoder.encode(registry)
        data.append(0x0A)

        let destination = fileURL(stateDirectory: stateDirectory).path
        let tempPath = (stateDirectory as NSString)
            .appendingPathComponent(".hosts.json.\(UUID().uuidString).tmp")
        let fd = open(tempPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var cleanupTemp = true
        defer {
            if cleanupTemp {
                unlink(tempPath)
            }
        }
        do {
            _ = fchmod(fd, 0o600)
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var writtenTotal = 0
                while writtenTotal < raw.count {
                    let wrote = write(fd, base.advanced(by: writtenTotal), raw.count - writtenTotal)
                    if wrote > 0 {
                        writtenTotal += wrote
                    } else if wrote < 0, errno == EINTR {
                        continue
                    } else {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    }
                }
            }
            if fsync(fd) < 0 {
                // Best-effort on filesystems without fsync support, fail on real I/O errors.
                let err = errno
                if err != EINVAL && err != ENOTSUP && err != EROFS {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
                }
            }
            if close(fd) < 0 {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } catch {
            _ = close(fd)
            throw error
        }
        guard rename(tempPath, destination) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        cleanupTemp = false
    }

    static func migrateFromUserDefaultsIfNeeded(
        defaults: UserDefaults = .standard,
        stateDirectory: String
    ) throws {
        let path = fileURL(stateDirectory: stateDirectory).path
        guard !FileManager.default.fileExists(atPath: path) else { return }
        let pairedData = defaults.data(forKey: pairedHostsDefaultsKey)
        let recent = defaults.stringArray(forKey: recentHostsDefaultsKey)
        guard pairedData != nil || recent != nil else { return }
        var registry = MuxHostRegistry()
        if let pairedData,
           let decoded = try? JSONDecoder().decode([MuxPeerHost].self, from: pairedData) {
            registry.pairedHosts = decoded
        }
        if let recent {
            registry.recentSshHosts = recent
        }
        try save(registry, stateDirectory: stateDirectory)
    }
}
