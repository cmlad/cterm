import Foundation
import os

nonisolated enum SttRecognizerError: LocalizedError {
    case recognizerInitFailed

    var errorDescription: String? {
        switch self {
        case .recognizerInitFailed:
            return "Failed to load speech recognition model"
        }
    }
}

/// Dedicated background `sherpa-onnx` offline recognizer worker.
/// Coalesces stale ~450 ms partials (at most 1 pending), prioritizes finalized segments
/// (bounded queue ≤ 4), and tracks MainActor deliveries so `finishSession` awaits full UI application.
nonisolated final class SttRecognizerWorker: @unchecked Sendable {
    private static let maxQueuedSegments = 4
    private static let idleUnloadSeconds: TimeInterval = 300

    private let inferenceQueue = DispatchQueue(label: "com.cmlad.cterm.stt.inference", qos: .userInitiated)
    private var recognizer: OpaquePointer?
    private var loadedPaths: SttResolvedModelPaths?
    private var idleUnloadWorkItem: DispatchWorkItem?

    private struct QueuedItem: Sendable {
        let sessionID: UInt64
        let utteranceID: UInt64
        let audio: [Float]
        let isFinal: Bool
    }

    private struct LockedState: Sendable {
        var activeSessionID: UInt64 = 0
        var segmentQueue: [QueuedItem] = []
        var pendingPartial: QueuedItem?
        var isPumping: Bool = false
        var onPartial: (@MainActor @Sendable (UInt64, UInt64, String) -> Void)?
        var onSegment: (@MainActor @Sendable (UInt64, UInt64, String) -> Void)?
        var deliveryTail: Task<Void, Never>?
    }

    private let state = OSAllocatedUnfairLock(initialState: LockedState())

    func warmLoad(paths: SttResolvedModelPaths) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            inferenceQueue.async {
                self.cancelIdleUnloadTimerLockedOnQueue()
                if self.recognizer != nil, self.loadedPaths == paths {
                    continuation.resume()
                    return
                }
                if let existing = self.recognizer {
                    SherpaOnnxDestroyOfflineRecognizer(existing)
                    self.recognizer = nil
                    self.loadedPaths = nil
                }
                guard let created = Self.createRecognizer(paths: paths) else {
                    continuation.resume(throwing: SttRecognizerError.recognizerInitFailed)
                    return
                }
                self.recognizer = created
                self.loadedPaths = paths
                continuation.resume()
            }
        }
    }

    func beginSession(
        sessionID: UInt64,
        onPartial: @escaping @MainActor @Sendable (UInt64, UInt64, String) -> Void,
        onSegment: @escaping @MainActor @Sendable (UInt64, UInt64, String) -> Void
    ) {
        inferenceQueue.async {
            self.cancelIdleUnloadTimerLockedOnQueue()
        }
        state.withLock { s in
            s.activeSessionID = sessionID
            s.segmentQueue.removeAll(keepingCapacity: true)
            s.pendingPartial = nil
            s.onPartial = onPartial
            s.onSegment = onSegment
        }
    }

    func enqueue(sessionID: UInt64, events: [SttEndpointerEvent]) {
        guard !events.isEmpty else { return }
        let shouldStartPump: Bool = state.withLock { s in
            guard s.activeSessionID == sessionID else { return false }
            for ev in events {
                switch ev {
                case .segment(let uid, let audio):
                    if s.segmentQueue.count >= Self.maxQueuedSegments {
                        s.segmentQueue.removeFirst()
                    }
                    s.segmentQueue.append(QueuedItem(sessionID: sessionID, utteranceID: uid, audio: audio, isFinal: true))
                    if let pending = s.pendingPartial, pending.utteranceID <= uid {
                        s.pendingPartial = nil
                    }
                case .partial(let uid, let audio):
                    s.pendingPartial = QueuedItem(sessionID: sessionID, utteranceID: uid, audio: audio, isFinal: false)
                }
            }
            if !s.isPumping {
                s.isPumping = true
                return true
            }
            return false
        }
        if shouldStartPump {
            inferenceQueue.async { [weak self] in
                self?.pump()
            }
        }
    }

    func finishSession(sessionID: UInt64, finalEvents: [SttEndpointerEvent]) async {
        let shouldStartPump: Bool = state.withLock { s in
            guard s.activeSessionID == sessionID else { return false }
            s.pendingPartial = nil
            for ev in finalEvents {
                if case .segment(let uid, let audio) = ev {
                    if s.segmentQueue.count >= Self.maxQueuedSegments {
                        s.segmentQueue.removeFirst()
                    }
                    s.segmentQueue.append(QueuedItem(sessionID: sessionID, utteranceID: uid, audio: audio, isFinal: true))
                }
            }
            if !s.isPumping, !s.segmentQueue.isEmpty {
                s.isPumping = true
                return true
            }
            return false
        }
        if shouldStartPump {
            inferenceQueue.async { [weak self] in
                self?.pump()
            }
        }

        // Wait for inferenceQueue to finish draining all queued segments for this session.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            inferenceQueue.async {
                self.scheduleIdleUnloadTimerOnQueue()
                continuation.resume()
            }
        }

        // Await all MainActor deliveries scheduled for this session so finals are applied before retiring.
        let tail = state.withLock { $0.deliveryTail }
        await tail?.value
    }

    func cancelSession(sessionID: UInt64) {
        state.withLock { s in
            if s.activeSessionID == sessionID {
                s.activeSessionID = 0
                s.segmentQueue.removeAll(keepingCapacity: false)
                s.pendingPartial = nil
                s.onPartial = nil
                s.onSegment = nil
            }
        }
        inferenceQueue.async {
            self.scheduleIdleUnloadTimerOnQueue()
        }
    }

    func shutdown() {
        state.withLock { s in
            s.activeSessionID = 0
            s.segmentQueue.removeAll(keepingCapacity: false)
            s.pendingPartial = nil
            s.onPartial = nil
            s.onSegment = nil
        }
        inferenceQueue.sync {
            self.cancelIdleUnloadTimerLockedOnQueue()
            if let existing = self.recognizer {
                SherpaOnnxDestroyOfflineRecognizer(existing)
                self.recognizer = nil
                self.loadedPaths = nil
            }
        }
    }

    private func pump() {
        while true {
            let nextItem: QueuedItem? = state.withLock { s in
                if !s.segmentQueue.isEmpty {
                    return s.segmentQueue.removeFirst()
                }
                if let partial = s.pendingPartial {
                    s.pendingPartial = nil
                    return partial
                }
                s.isPumping = false
                return nil
            }
            guard let item = nextItem else { return }

            let stillValid = state.withLock { $0.activeSessionID == item.sessionID }
            guard stillValid else { continue }

            let text = decode(audio: item.audio)

            state.withLock { s in
                guard s.activeSessionID == item.sessionID else { return }
                let prev = s.deliveryTail
                if item.isFinal {
                    guard let callback = s.onSegment else { return }
                    s.deliveryTail = Task { @MainActor in
                        await prev?.value
                        callback(item.sessionID, item.utteranceID, text)
                    }
                } else {
                    guard let callback = s.onPartial else { return }
                    s.deliveryTail = Task { @MainActor in
                        await prev?.value
                        callback(item.sessionID, item.utteranceID, text)
                    }
                }
            }
        }
    }

    private func decode(audio: [Float]) -> String {
        guard let recognizer, !audio.isEmpty else { return "" }
        guard let stream = SherpaOnnxCreateOfflineStream(recognizer) else { return "" }
        defer { SherpaOnnxDestroyOfflineStream(stream) }

        audio.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress {
                SherpaOnnxAcceptWaveformOffline(stream, Int32(SttUtteranceTimeline.sampleRate), base, Int32(audio.count))
            }
        }
        SherpaOnnxDecodeOfflineStream(recognizer, stream)
        guard let resultPtr = SherpaOnnxGetOfflineStreamResult(stream) else { return "" }
        defer { SherpaOnnxDestroyOfflineRecognizerResult(resultPtr) }
        guard let textPtr = resultPtr.pointee.text else { return "" }
        return String(cString: textPtr).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func cancelIdleUnloadTimerLockedOnQueue() {
        idleUnloadWorkItem?.cancel()
        idleUnloadWorkItem = nil
    }

    private func scheduleIdleUnloadTimerOnQueue() {
        idleUnloadWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let isIdle = self.state.withLock { $0.activeSessionID == 0 && !$0.isPumping }
            guard isIdle else { return }
            if let existing = self.recognizer {
                SherpaOnnxDestroyOfflineRecognizer(existing)
                self.recognizer = nil
                self.loadedPaths = nil
            }
            self.idleUnloadWorkItem = nil
        }
        idleUnloadWorkItem = work
        inferenceQueue.asyncAfter(deadline: .now() + Self.idleUnloadSeconds, execute: work)
    }

    private static func createRecognizer(paths: SttResolvedModelPaths) -> OpaquePointer? {
        let threads = Int32(max(1, min(4, ProcessInfo.processInfo.processorCount)))
        return paths.encoder.withCString { encoderCStr in
            paths.decoder.withCString { decoderCStr in
                paths.joiner.withCString { joinerCStr in
                    paths.tokens.withCString { tokensCStr in
                        "cpu".withCString { providerCStr in
                            "nemo_transducer".withCString { modelTypeCStr in
                                "greedy_search".withCString { decodingCStr in
                                    var config = SherpaOnnxOfflineRecognizerConfig()
                                    config.feat_config.sample_rate = Int32(SttUtteranceTimeline.sampleRate)
                                    config.feat_config.feature_dim = 80
                                    config.model_config.transducer.encoder = encoderCStr
                                    config.model_config.transducer.decoder = decoderCStr
                                    config.model_config.transducer.joiner = joinerCStr
                                    config.model_config.tokens = tokensCStr
                                    config.model_config.num_threads = threads
                                    config.model_config.debug = 0
                                    config.model_config.provider = providerCStr
                                    config.model_config.model_type = modelTypeCStr
                                    config.decoding_method = decodingCStr
                                    config.max_active_paths = 4
                                    return SherpaOnnxCreateOfflineRecognizer(&config)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
