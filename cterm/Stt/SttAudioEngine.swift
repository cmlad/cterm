@preconcurrency import AVFoundation
import Foundation
import os

nonisolated enum SttAudioEngineError: LocalizedError {
    case invalidInputFormat
    case converterInitFailed
    case vadInitFailed
    case captureBacklogOverflow
    case audioConfigurationChanged

    var errorDescription: String? {
        switch self {
        case .invalidInputFormat:
            return "No active microphone input format available"
        case .converterInitFailed:
            return "Failed to configure 16 kHz audio resampler"
        case .vadInitFailed:
            return "Failed to initialize Silero VAD"
        case .captureBacklogOverflow:
            return "Audio capture overloaded"
        case .audioConfigurationChanged:
            return "Audio input device changed"
        }
    }
}

/// Per-session 16 kHz mono Float32 microphone capture + Silero VAD + `SttUtteranceTimeline`
/// running on a dedicated serial capture queue.
nonisolated final class SttAudioEngine: @unchecked Sendable {
    private static let maxPendingCaptureBuffers = 32

    private struct TapBacklogState: Sendable {
        var pendingCount: Int = 0
        var reportedOverflow: Bool = false
    }

    private let captureQueue = DispatchQueue(label: "com.cmlad.cterm.stt.capture", qos: .userInitiated)
    private let tapBacklog = OSAllocatedUnfairLock(initialState: TapBacklogState())
    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var vad: OpaquePointer?
    private var timeline = SttUtteranceTimeline()
    private var isRunning = false
    private var smoothedLevel: Float = 0
    private var lastLevelReportUptime: TimeInterval = 0
    private var onLevel: (@Sendable (Float) -> Void)?
    private var onEvents: (@Sendable ([SttEndpointerEvent]) -> Void)?
    private var configChangeObserver: NSObjectProtocol?

    func start(
        vadModelPath: String,
        onLevel: @escaping @Sendable (Float) -> Void,
        onEvents: @escaping @Sendable ([SttEndpointerEvent]) -> Void,
        onError: @escaping @Sendable (Error) -> Void
    ) throws {
        _ = stop(flush: false)

        let audioEngine = AVAudioEngine()
        let inputNode = audioEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw SttAudioEngineError.invalidInputFormat
        }
        guard let outFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(SttUtteranceTimeline.sampleRate),
            channels: 1,
            interleaved: false
        ) else {
            throw SttAudioEngineError.converterInitFailed
        }
        guard let audioConverter = AVAudioConverter(from: inputFormat, to: outFormat) else {
            throw SttAudioEngineError.converterInitFailed
        }

        guard let createdVad = Self.createVad(modelPath: vadModelPath) else {
            throw SttAudioEngineError.vadInitFailed
        }

        tapBacklog.withLock {
            $0.pendingCount = 0
            $0.reportedOverflow = false
        }
        captureQueue.sync {
            self.engine = audioEngine
            self.converter = audioConverter
            self.targetFormat = outFormat
            self.vad = createdVad
            self.timeline = SttUtteranceTimeline()
            self.smoothedLevel = 0
            self.lastLevelReportUptime = 0
            self.onLevel = onLevel
            self.onEvents = onEvents
            self.isRunning = true
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            let admitted: (ok: Bool, shouldReportOverflow: Bool) = self.tapBacklog.withLock { state in
                if state.pendingCount >= Self.maxPendingCaptureBuffers {
                    let report = !state.reportedOverflow
                    state.reportedOverflow = true
                    return (false, report)
                }
                state.pendingCount += 1
                return (true, false)
            }
            guard admitted.ok else {
                if admitted.shouldReportOverflow {
                    onError(SttAudioEngineError.captureBacklogOverflow)
                }
                return
            }
            let copied = Self.copyBuffer(buffer)
            self.captureQueue.async {
                defer {
                    self.tapBacklog.withLock { $0.pendingCount = max(0, $0.pendingCount - 1) }
                }
                self.processInputBuffer(copied)
            }
        }

        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.captureQueue.async {
                guard self.isRunning else { return }
                self.isRunning = false
                onError(SttAudioEngineError.audioConfigurationChanged)
            }
        }
        captureQueue.sync {
            self.configChangeObserver = observer
        }

        do {
            audioEngine.prepare()
            try audioEngine.start()
        } catch {
            _ = stop(flush: false)
            onError(error)
            throw error
        }
    }

    func stop(flush: Bool) -> [SttEndpointerEvent] {
        var engineToStop: AVAudioEngine?
        var observerToRemove: NSObjectProtocol?
        captureQueue.sync {
            engineToStop = self.engine
            self.engine = nil
            observerToRemove = self.configChangeObserver
            self.configChangeObserver = nil
            self.isRunning = false
        }
        if let observerToRemove {
            NotificationCenter.default.removeObserver(observerToRemove)
        }
        if let engineToStop {
            engineToStop.inputNode.removeTap(onBus: 0)
            engineToStop.stop()
        }

        return captureQueue.sync {
            var finalEvents: [SttEndpointerEvent] = []
            if flush, let vad = self.vad {
                finalEvents = self.timeline.flush { paddedWindow in
                    if !paddedWindow.isEmpty {
                        paddedWindow.withUnsafeBufferPointer { ptr in
                            if let base = ptr.baseAddress {
                                SherpaOnnxVoiceActivityDetectorAcceptWaveform(vad, base, Int32(paddedWindow.count))
                            }
                        }
                    }
                    SherpaOnnxVoiceActivityDetectorFlush(vad)
                    return Self.drainVadSegments(vad)
                }
            }
            if let vad = self.vad {
                SherpaOnnxDestroyVoiceActivityDetector(vad)
                self.vad = nil
            }
            self.converter = nil
            self.targetFormat = nil
            self.onLevel = nil
            self.onEvents = nil
            self.smoothedLevel = 0
            return finalEvents
        }
    }

    private func processInputBuffer(_ buffer: AVAudioPCMBuffer) {
        guard isRunning, let converter, let targetFormat, let vad else { return }
        let samples = resampleTo16kMono(buffer, converter: converter, targetFormat: targetFormat)
        guard !samples.isEmpty else { return }

        // Smoothed RMS level meter (~20 Hz).
        let rms = SttUtteranceTimeline.rms(of: samples)
        let normalized = min(1.0, max(0.0, (rms - 0.004) / 0.12))
        smoothedLevel = smoothedLevel * 0.65 + normalized * 0.35
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastLevelReportUptime >= 0.05 {
            lastLevelReportUptime = now
            onLevel?(smoothedLevel)
        }

        let events = timeline.appendAudio(
            samples,
            onHardRollover: {
                SherpaOnnxVoiceActivityDetectorReset(vad)
            },
            feedVadWindow: { window in
                window.withUnsafeBufferPointer { ptr in
                    if let base = ptr.baseAddress {
                        SherpaOnnxVoiceActivityDetectorAcceptWaveform(vad, base, Int32(window.count))
                    }
                }
                let detected = SherpaOnnxVoiceActivityDetectorDetected(vad) != 0
                let completed = Self.drainVadSegments(vad)
                return (detected: detected, completedSegments: completed)
            }
        )
        if !events.isEmpty {
            onEvents?(events)
        }
    }

    private func resampleTo16kMono(
        _ inputBuffer: AVAudioPCMBuffer,
        converter: AVAudioConverter,
        targetFormat: AVAudioFormat
    ) -> [Float] {
        let ratio = targetFormat.sampleRate / inputBuffer.format.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)) + 32
        guard capacity > 0, let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
            return []
        }

        final class InputBox: @unchecked Sendable {
            var consumed = false
            let buffer: AVAudioPCMBuffer
            init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
        }
        let box = InputBox(inputBuffer)
        var convError: NSError?
        let status = converter.convert(to: outBuffer, error: &convError) { _, outStatus in
            if box.consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            box.consumed = true
            outStatus.pointee = .haveData
            return box.buffer
        }
        guard status != .error, convError == nil, outBuffer.frameLength > 0,
              let channelData = outBuffer.floatChannelData?[0] else {
            return []
        }
        return Array(UnsafeBufferPointer(start: channelData, count: Int(outBuffer.frameLength)))
    }

    private static func copyBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else {
            return buffer
        }
        copy.frameLength = buffer.frameLength
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        if let src = buffer.floatChannelData, let dst = copy.floatChannelData {
            if buffer.format.isInterleaved {
                memcpy(dst[0], src[0], frames * channels * MemoryLayout<Float>.size)
            } else {
                for ch in 0..<channels {
                    memcpy(dst[ch], src[ch], frames * MemoryLayout<Float>.size)
                }
            }
        } else if let src = buffer.int16ChannelData, let dst = copy.int16ChannelData {
            if buffer.format.isInterleaved {
                memcpy(dst[0], src[0], frames * channels * MemoryLayout<Int16>.size)
            } else {
                for ch in 0..<channels {
                    memcpy(dst[ch], src[ch], frames * MemoryLayout<Int16>.size)
                }
            }
        } else if let src = buffer.int32ChannelData, let dst = copy.int32ChannelData {
            if buffer.format.isInterleaved {
                memcpy(dst[0], src[0], frames * channels * MemoryLayout<Int32>.size)
            } else {
                for ch in 0..<channels {
                    memcpy(dst[ch], src[ch], frames * MemoryLayout<Int32>.size)
                }
            }
        }
        return copy
    }

    private static func createVad(modelPath: String) -> OpaquePointer? {
        return modelPath.withCString { modelCStr in
            "cpu".withCString { providerCStr in
                var config = SherpaOnnxVadModelConfig()
                config.silero_vad.model = modelCStr
                config.silero_vad.threshold = 0.5
                config.silero_vad.min_silence_duration = 0.5
                config.silero_vad.min_speech_duration = 0.25
                config.silero_vad.window_size = Int32(SttUtteranceTimeline.defaultWindowSamples)
                // Keep Silero's internal threshold bump above SttUtteranceTimeline's 20 s hard rollover
                // so the timeline is the sole unambiguous owner of the 20 s split (no pre-roll sliver race).
                config.silero_vad.max_speech_duration = 25.0
                config.sample_rate = Int32(SttUtteranceTimeline.sampleRate)
                config.num_threads = 1
                config.provider = providerCStr
                config.debug = 0
                return SherpaOnnxCreateVoiceActivityDetector(&config, 60.0)
            }
        }
    }

    private static func drainVadSegments(_ vad: OpaquePointer) -> [(startSample: Int64, samples: [Float])] {
        var result: [(startSample: Int64, samples: [Float])] = []
        while SherpaOnnxVoiceActivityDetectorEmpty(vad) == 0 {
            if let segPtr = SherpaOnnxVoiceActivityDetectorFront(vad) {
                let seg = segPtr.pointee
                if seg.start >= 0, seg.n > 0, let samplesPtr = seg.samples {
                    let samples = Array(UnsafeBufferPointer(start: samplesPtr, count: Int(seg.n)))
                    result.append((startSample: seg.start, samples: samples))
                }
                SherpaOnnxDestroySpeechSegment(segPtr)
            }
            SherpaOnnxVoiceActivityDetectorPop(vad)
        }
        return result
    }
}
