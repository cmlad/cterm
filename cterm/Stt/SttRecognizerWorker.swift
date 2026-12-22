import Foundation

nonisolated enum SttRecognizerError: LocalizedError {
    case recognizerInitFailed

    var errorDescription: String? {
        switch self {
        case .recognizerInitFailed:
            return "Failed to load speech recognition model"
        }
    }
}

/// Thin C-API wrapper around `SttInferenceScheduler` owning the `SherpaOnnxOfflineRecognizer`.
nonisolated final class SttRecognizerWorker: @unchecked Sendable {
    private final class Box: @unchecked Sendable {
        var recognizer: OpaquePointer?
        var loadedPaths: SttResolvedModelPaths?

        func unload() {
            if let existing = recognizer {
                SherpaOnnxDestroyOfflineRecognizer(existing)
                recognizer = nil
                loadedPaths = nil
            }
        }
    }

    private let box = Box()
    private let scheduler: SttInferenceScheduler

    init() {
        let box = self.box
        self.scheduler = SttInferenceScheduler(
            maxQueuedSegments: 16,
            idleUnloadSeconds: 300,
            decodeAudio: { audio in
                Self.decodeOnInferenceQueue(recognizer: box.recognizer, audio: audio)
            },
            unloadModel: {
                box.unload()
            }
        )
    }

    func warmLoad(paths: SttResolvedModelPaths) async throws {
        let box = self.box
        try await scheduler.runOnInferenceQueue {
            if box.recognizer != nil, box.loadedPaths == paths {
                return
            }
            box.unload()
            guard let created = Self.createRecognizer(paths: paths) else {
                throw SttRecognizerError.recognizerInitFailed
            }
            box.recognizer = created
            box.loadedPaths = paths
        }
    }

    func beginSession(
        sessionID: UInt64,
        onPartial: @escaping @MainActor @Sendable (UInt64, UInt64, String) -> Void,
        onSegment: @escaping @MainActor @Sendable (UInt64, UInt64, String) -> Void,
        onOverload: @escaping @MainActor @Sendable (UInt64) -> Void
    ) {
        scheduler.beginSession(
            sessionID: sessionID,
            onPartial: onPartial,
            onSegment: onSegment,
            onOverload: onOverload
        )
    }

    func enqueue(sessionID: UInt64, events: [SttEndpointerEvent]) {
        scheduler.enqueue(sessionID: sessionID, events: events)
    }

    func finishSession(sessionID: UInt64, finalEvents: [SttEndpointerEvent]) async {
        await scheduler.finishSession(sessionID: sessionID, finalEvents: finalEvents)
    }

    func cancelSession(sessionID: UInt64) {
        scheduler.cancelSession(sessionID: sessionID)
    }

    func shutdown() {
        scheduler.shutdown()
    }

    private static func decodeOnInferenceQueue(recognizer: OpaquePointer?, audio: [Float]) -> String {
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
