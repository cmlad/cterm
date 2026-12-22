import CryptoKit
import Foundation

nonisolated struct SttResolvedModelPaths: Sendable, Equatable {
    let encoder: String
    let decoder: String
    let joiner: String
    let tokens: String
    let sileroVad: String
}

nonisolated struct SttModelFileSpec: Sendable, Equatable {
    let repo: String
    let revision: String
    let filename: String
    let expectedBytes: Int64
    let expectedSha256: String

    var relativePath: String { "\(repo)/\(filename)" }

    var downloadURL: URL {
        URL(string: "https://huggingface.co/\(repo)/resolve/\(revision)/\(filename)")!
    }
}

nonisolated struct SttModelManifest: Sendable {
    static let revisionKey = "fluid-speech-pro-fa588e9f-silero-4eb44574"

    static let fluidRepo = "FluidVoice-Labs/fluid-speech-pro-onnx"
    static let fluidRevision = "fa588e9f87f1b9ad0ca2e2d8f7eaf84dc3803581"
    static let sileroRepo = "istupakov/silero-vad-onnx"
    static let sileroRevision = "4eb445749f1adca3812a6a971e870c7d344d733d"

    static let files: [SttModelFileSpec] = [
        SttModelFileSpec(
            repo: fluidRepo,
            revision: fluidRevision,
            filename: "encoder-model.int8.onnx",
            expectedBytes: 955_592,
            expectedSha256: "07ad77459bd3bb165c2c53e978ed1dfd64c6e129b18af2ec5ee38343be1d4451"
        ),
        SttModelFileSpec(
            repo: fluidRepo,
            revision: fluidRevision,
            filename: "encoder-model.int8.onnx.data",
            expectedBytes: 745_971_712,
            expectedSha256: "d2f8bfbb1fa399f207cde85aa3fabee0d67f6730cb31cbf31832c10de69f9c3c"
        ),
        SttModelFileSpec(
            repo: fluidRepo,
            revision: fluidRevision,
            filename: "decoder.int8.onnx",
            expectedBytes: 4_797,
            expectedSha256: "0bd3e225124a8a90373e500f62516270fd85fdf42237aa569489b232d21cac08"
        ),
        SttModelFileSpec(
            repo: fluidRepo,
            revision: fluidRevision,
            filename: "decoder.int8.onnx.data",
            expectedBytes: 47_251_456,
            expectedSha256: "632c3cbf59d3e52d2f7f4dda3bf8e28c045f7a3bb3dbef0f44529ba63926efaa"
        ),
        SttModelFileSpec(
            repo: fluidRepo,
            revision: fluidRevision,
            filename: "joiner.int8.onnx",
            expectedBytes: 2_754,
            expectedSha256: "c0e995b659ed5e15fc0c38408ee56cd9a03e6d3329f304c32b9d5017c8cdd381"
        ),
        SttModelFileSpec(
            repo: fluidRepo,
            revision: fluidRevision,
            filename: "joiner.int8.onnx.data",
            expectedBytes: 6_564_352,
            expectedSha256: "7473427ab99417fae8cf7025ba11507cb5dcc223194bae2f79064dde0936d0af"
        ),
        SttModelFileSpec(
            repo: fluidRepo,
            revision: fluidRevision,
            filename: "vocab.txt",
            expectedBytes: 93_939,
            expectedSha256: "d58544679ea4bc6ac563d1f545eb7d474bd6cfa467f0a6e2c1dc1c7d37e3c35d"
        ),
        SttModelFileSpec(
            repo: sileroRepo,
            revision: sileroRevision,
            filename: "silero_vad.onnx",
            expectedBytes: 2_204_103,
            expectedSha256: "f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31"
        ),
    ]

    static var totalBytes: Int64 {
        files.reduce(0) { $0 + $1.expectedBytes }
    }

    static func resolvePaths(in root: URL) -> SttResolvedModelPaths {
        let fluidDir = root.appendingPathComponent(fluidRepo, isDirectory: true)
        let sileroDir = root.appendingPathComponent(sileroRepo, isDirectory: true)
        return SttResolvedModelPaths(
            encoder: fluidDir.appendingPathComponent("encoder-model.int8.onnx").path,
            decoder: fluidDir.appendingPathComponent("decoder.int8.onnx").path,
            joiner: fluidDir.appendingPathComponent("joiner.int8.onnx").path,
            tokens: fluidDir.appendingPathComponent("vocab.txt").path,
            sileroVad: sileroDir.appendingPathComponent("silero_vad.onnx").path
        )
    }
}

nonisolated enum SttModelStoreError: LocalizedError {
    case httpStatus(Int, String)
    case sizeMismatch(file: String, expected: Int64, actual: Int64)
    case checksumMismatch(file: String)
    case fileWriteFailed(String)

    var errorDescription: String? {
        switch self {
        case .httpStatus(let code, let file):
            return "Model download failed (HTTP \(code)) for \(file)"
        case .sizeMismatch(let file, _, _):
            return "Model download incomplete for \(file)"
        case .checksumMismatch(let file):
            return "Model checksum verification failed for \(file)"
        case .fileWriteFailed(let file):
            return "Failed to save model file \(file)"
        }
    }
}

private nonisolated struct OmpCacheVerificationRecord: Codable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        let size: Int64
        let mtimeIntervalSince1970: Double
    }
    let revision: String
    let files: [String: Entry]
}

/// Manages local pinned STT model resolution, zero-copy `~/.omp` cache reuse,
/// and streaming SHA-256 verified on-demand downloads with atomic publish.
nonisolated final class SttModelStore: @unchecked Sendable {
    private let sttBaseDir: URL
    private let ompCacheDir: URL
    private let manifestFiles: [SttModelFileSpec]
    private let urlSessionConfiguration: URLSessionConfiguration

    init(
        sttBaseDir: URL? = nil,
        ompCacheDir: URL? = nil,
        manifestFiles: [SttModelFileSpec] = SttModelManifest.files,
        urlSessionConfiguration: URLSessionConfiguration = .ephemeral
    ) {
        let fm = FileManager.default
        if let sttBaseDir {
            self.sttBaseDir = sttBaseDir
        } else {
            let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            self.sttBaseDir = appSupport.appendingPathComponent("cterm/stt", isDirectory: true)
        }
        self.ompCacheDir = ompCacheDir
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent(".omp/agent/cache/tiny-models", isDirectory: true)
        self.manifestFiles = manifestFiles
        self.urlSessionConfiguration = urlSessionConfiguration
    }

    private var managedBundleDir: URL {
        sttBaseDir.appendingPathComponent("models/\(SttModelManifest.revisionKey)", isDirectory: true)
    }

    private var ompVerificationRecordURL: URL {
        sttBaseDir.appendingPathComponent("omp-cache-verified.json")
    }

    func ensureModels(
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> SttResolvedModelPaths {
        let workerTask = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()

            // 1. Check cTerm-managed verified bundle.
            if self.isManagedBundleValid(at: self.managedBundleDir) {
                return SttModelManifest.resolvePaths(in: self.managedBundleDir)
            }

            // 2. Check external ~/.omp cache for zero-copy reuse.
            if try self.verifyAndRecordExternalOmpCache() {
                return SttModelManifest.resolvePaths(in: self.ompCacheDir)
            }

            // 3. Download on demand into staging, verify per-file SHA-256 while streaming, and publish atomically.
            return try await self.downloadAndPublish(onProgress: onProgress)
        }
        return try await withTaskCancellationHandler {
            try await workerTask.value
        } onCancel: {
            workerTask.cancel()
        }
    }

    private func isManagedBundleValid(at dir: URL) -> Bool {
        let fm = FileManager.default
        let marker = dir.appendingPathComponent(".verified")
        guard let markerContent = try? String(contentsOf: marker, encoding: .utf8),
              markerContent.trimmingCharacters(in: .whitespacesAndNewlines) == SttModelManifest.revisionKey else {
            return false
        }
        for spec in manifestFiles {
            let fileURL = dir.appendingPathComponent(spec.relativePath)
            guard let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
                  let size = (attrs[.size] as? NSNumber)?.int64Value,
                  size == spec.expectedBytes else {
                return false
            }
        }
        return true
    }

    private func verifyAndRecordExternalOmpCache() throws -> Bool {
        let fm = FileManager.default
        var currentEntries: [String: OmpCacheVerificationRecord.Entry] = [:]
        currentEntries.reserveCapacity(manifestFiles.count)

        for spec in manifestFiles {
            let fileURL = ompCacheDir.appendingPathComponent(spec.relativePath)
            guard let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
                  let size = (attrs[.size] as? NSNumber)?.int64Value,
                  size == spec.expectedBytes,
                  let mtime = attrs[.modificationDate] as? Date else {
                return false
            }
            currentEntries[spec.relativePath] = OmpCacheVerificationRecord.Entry(
                size: size,
                mtimeIntervalSince1970: mtime.timeIntervalSince1970
            )
        }

        // Fast path: previously verified with identical revision + per-file size & mtime.
        if let data = try? Data(contentsOf: ompVerificationRecordURL),
           let record = try? JSONDecoder().decode(OmpCacheVerificationRecord.self, from: data),
           record.revision == SttModelManifest.revisionKey,
           record.files == currentEntries {
            return true
        }

        // Stream-hash all manifest files off-main to verify exact SHA-256 match.
        for spec in manifestFiles {
            try Task.checkCancellation()
            let fileURL = ompCacheDir.appendingPathComponent(spec.relativePath)
            guard let actual = try? Self.sha256File(at: fileURL), actual == spec.expectedSha256 else {
                return false
            }
        }

        let record = OmpCacheVerificationRecord(revision: SttModelManifest.revisionKey, files: currentEntries)
        try? fm.createDirectory(at: sttBaseDir, withIntermediateDirectories: true)
        if let encoded = try? JSONEncoder().encode(record) {
            try? encoded.write(to: ompVerificationRecordURL, options: .atomic)
        }
        return true
    }

    private func downloadAndPublish(
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> SttResolvedModelPaths {
        let fm = FileManager.default
        try fm.createDirectory(at: sttBaseDir, withIntermediateDirectories: true)
        let stagingDir = sttBaseDir.appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        do {
            let manifestTotalBytes = manifestFiles.reduce(Int64(0)) { $0 + $1.expectedBytes }
            let totalBytes = Double(max(1, manifestTotalBytes))
            var completedBytes: Int64 = 0
            onProgress(0)

            for spec in manifestFiles {
                try Task.checkCancellation()
                let destURL = stagingDir.appendingPathComponent(spec.relativePath)
                try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)

                let baseCompleted = completedBytes
                try await Self.downloadAndVerifyFile(
                    spec: spec,
                    to: destURL,
                    sessionConfiguration: urlSessionConfiguration
                ) { fileBytes in
                    let fraction = min(1.0, max(0.0, Double(baseCompleted + fileBytes) / totalBytes))
                    onProgress(fraction)
                }
                completedBytes += spec.expectedBytes
                onProgress(min(1.0, Double(completedBytes) / totalBytes))
            }

            let markerURL = stagingDir.appendingPathComponent(".verified")
            try SttModelManifest.revisionKey.write(to: markerURL, atomically: true, encoding: .utf8)

            let modelsParent = managedBundleDir.deletingLastPathComponent()
            try fm.createDirectory(at: modelsParent, withIntermediateDirectories: true)

            if isManagedBundleValid(at: managedBundleDir) {
                try? fm.removeItem(at: stagingDir)
                return SttModelManifest.resolvePaths(in: managedBundleDir)
            }
            if fm.fileExists(atPath: managedBundleDir.path) {
                try? fm.removeItem(at: managedBundleDir)
            }
            do {
                try fm.moveItem(at: stagingDir, to: managedBundleDir)
            } catch {
                if isManagedBundleValid(at: managedBundleDir) {
                    try? fm.removeItem(at: stagingDir)
                    return SttModelManifest.resolvePaths(in: managedBundleDir)
                }
                throw error
            }
            return SttModelManifest.resolvePaths(in: managedBundleDir)
        } catch {
            try? fm.removeItem(at: stagingDir)
            throw error
        }
    }

    private static func sha256File(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty else {
                break
            }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func downloadAndVerifyFile(
        spec: SttModelFileSpec,
        to destination: URL,
        sessionConfiguration: URLSessionConfiguration,
        onBytesWritten: @escaping @Sendable (Int64) -> Void
    ) async throws {
        try Task.checkCancellation()
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        guard fm.createFile(atPath: destination.path, contents: nil) else {
            throw SttModelStoreError.fileWriteFailed(spec.filename)
        }
        let handle = try FileHandle(forWritingTo: destination)

        let delegate = StreamingDownloadDelegate(
            spec: spec,
            fileHandle: handle,
            onBytesWritten: onBytesWritten
        )
        let config = (sessionConfiguration.copy() as? URLSessionConfiguration) ?? .ephemeral
        config.waitsForConnectivity = true
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let task = session.dataTask(with: spec.downloadURL)
                if delegate.start(continuation: continuation, task: task) {
                    task.resume()
                }
            }
        } onCancel: {
            delegate.cancel()
        }
    }
}

private nonisolated final class StreamingDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let spec: SttModelFileSpec
    private let fileHandle: FileHandle
    private let onBytesWritten: @Sendable (Int64) -> Void
    private let lock = NSLock()
    private var hasher = SHA256()
    private var bytesWritten: Int64 = 0
    private var lastReportedBytes: Int64 = 0
    private var continuation: CheckedContinuation<Void, Error>?
    private var task: URLSessionDataTask?
    private var failedError: Error?
    private var closed = false
    private var cancelled = false

    init(
        spec: SttModelFileSpec,
        fileHandle: FileHandle,
        onBytesWritten: @escaping @Sendable (Int64) -> Void
    ) {
        self.spec = spec
        self.fileHandle = fileHandle
        self.onBytesWritten = onBytesWritten
    }

    func start(continuation: CheckedContinuation<Void, Error>, task: URLSessionDataTask) -> Bool {
        lock.lock()
        if cancelled {
            if !closed {
                closed = true
                try? fileHandle.close()
            }
            lock.unlock()
            task.cancel()
            continuation.resume(throwing: CancellationError())
            return false
        }
        self.continuation = continuation
        self.task = task
        lock.unlock()
        return true
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let t = task
        lock.unlock()
        t?.cancel()
    }

    private func finish(with result: Result<Void, Error>) {
        lock.lock()
        if !closed {
            closed = true
            try? fileHandle.close()
        }
        let cont = continuation
        continuation = nil
        task = nil
        lock.unlock()
        guard let cont else { return }
        switch result {
        case .success:
            cont.resume()
        case .failure(let error):
            cont.resume(throwing: error)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            lock.lock()
            failedError = SttModelStoreError.httpStatus(http.statusCode, spec.filename)
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        if closed || failedError != nil {
            lock.unlock()
            return
        }
        do {
            try fileHandle.write(contentsOf: data)
            hasher.update(data: data)
            bytesWritten += Int64(data.count)
            let shouldReport = (bytesWritten - lastReportedBytes) >= 262_144
            let current = bytesWritten
            if shouldReport { lastReportedBytes = current }
            lock.unlock()
            if shouldReport {
                onBytesWritten(current)
            }
        } catch {
            failedError = error
            lock.unlock()
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let capturedError = failedError ?? error
        let total = bytesWritten
        let digestHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        lock.unlock()

        if let capturedError {
            if (capturedError as NSError).domain == NSURLErrorDomain,
               (capturedError as NSError).code == NSURLErrorCancelled {
                finish(with: .failure(CancellationError()))
            } else {
                finish(with: .failure(capturedError))
            }
            return
        }
        if total != spec.expectedBytes {
            finish(with: .failure(SttModelStoreError.sizeMismatch(
                file: spec.filename,
                expected: spec.expectedBytes,
                actual: total
            )))
            return
        }
        if digestHex != spec.expectedSha256 {
            finish(with: .failure(SttModelStoreError.checksumMismatch(file: spec.filename)))
            return
        }
        onBytesWritten(total)
        finish(with: .success(()))
    }
}
