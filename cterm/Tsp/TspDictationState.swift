import Foundation
import CoreGraphics

nonisolated enum TspDictationUiState: Equatable, Sendable {
    case idle
    case downloading(progress: Double)
    case starting
    case recording(level: CGFloat, startedAtUptime: TimeInterval, partialPreview: String)
    case finalizing
    case error(String)

    var isActive: Bool {
        switch self {
        case .idle, .error:
            return false
        case .downloading, .starting, .recording, .finalizing:
            return true
        }
    }

    var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }
}

nonisolated enum SttEndpointerEvent: Sendable, Equatable {
    case partial(utteranceID: UInt64, audio: [Float])
    case segment(utteranceID: UInt64, audio: [Float])
}

/// Pure-Swift single-timeline endpointer state machine (16 kHz mono Float32).
/// Coordinates Silero VAD 512-sample windows, 600 ms speech-onset pre-roll,
/// ~450 ms partial cadence, uninterrupted 20 s hard rollover (never overlapping
/// subsequent Silero VAD segments), and trailing `< 512` sub-window flush.
nonisolated struct SttUtteranceTimeline: Sendable {
    static let sampleRate: Int = 16_000
    static let defaultWindowSamples: Int = 512
    static let defaultPreRollSamples: Int = 9_600       // 600 ms
    static let defaultPartialIntervalSamples: Int = 7_200 // 450 ms
    static let defaultMaxUtteranceSamples: Int = 320_000  // 20 s
    static let defaultMinFlushSamples: Int = 4_000        // 250 ms
    static let defaultMinFlushRms: Float = 0.003

    let windowSamples: Int
    let preRollSamples: Int
    let partialIntervalSamples: Int
    let maxUtteranceSamples: Int
    let minFlushSamples: Int
    let minFlushRms: Float

    private(set) var totalSamplesPushed: Int64 = 0
    private(set) var lastEmittedEndSample: Int64 = 0
    private(set) var utteranceID: UInt64 = 1
    private(set) var inSpeech: Bool = false
    private(set) var activeStartSample: Int64 = 0
    private(set) var activeBuffer: [Float] = []
    private(set) var samplesSincePartial: Int = 0
    private(set) var preRollRing: [Float] = []
    private(set) var trailingSubWindow: [Float] = []

    init(
        windowSamples: Int = SttUtteranceTimeline.defaultWindowSamples,
        preRollSamples: Int = SttUtteranceTimeline.defaultPreRollSamples,
        partialIntervalSamples: Int = SttUtteranceTimeline.defaultPartialIntervalSamples,
        maxUtteranceSamples: Int = SttUtteranceTimeline.defaultMaxUtteranceSamples,
        minFlushSamples: Int = SttUtteranceTimeline.defaultMinFlushSamples,
        minFlushRms: Float = SttUtteranceTimeline.defaultMinFlushRms
    ) {
        self.windowSamples = windowSamples
        self.preRollSamples = preRollSamples
        self.partialIntervalSamples = partialIntervalSamples
        self.maxUtteranceSamples = maxUtteranceSamples
        self.minFlushSamples = minFlushSamples
        self.minFlushRms = minFlushRms
    }

    mutating func appendAudio(
        _ samples: [Float],
        feedVadWindow: ([Float]) -> (detected: Bool, completedSegments: [(startSample: Int64, samples: [Float])])
    ) -> [SttEndpointerEvent] {
        guard !samples.isEmpty else { return [] }
        trailingSubWindow.append(contentsOf: samples)
        guard trailingSubWindow.count >= windowSamples else { return [] }

        var events: [SttEndpointerEvent] = []
        var offset = 0
        while offset + windowSamples <= trailingSubWindow.count {
            let window = Array(trailingSubWindow[offset..<(offset + windowSamples)])
            offset += windowSamples

            totalSamplesPushed += Int64(windowSamples)
            preRollRing.append(contentsOf: window)
            if preRollRing.count > preRollSamples {
                preRollRing.removeFirst(preRollRing.count - preRollSamples)
            }

            let vadResult = feedVadWindow(window)

            if !vadResult.completedSegments.isEmpty {
                for seg in vadResult.completedSegments {
                    emitClippedSegment(startSample: seg.startSample, samples: seg.samples, into: &events)
                }
                activeBuffer.removeAll(keepingCapacity: true)
                samplesSincePartial = 0
                inSpeech = false
            }

            if vadResult.detected || inSpeech {
                if !inSpeech {
                    let ringStart = totalSamplesPushed - Int64(preRollRing.count)
                    let seedStart = max(ringStart, lastEmittedEndSample)
                    let dropCount = Int(seedStart - ringStart)
                    if dropCount < preRollRing.count {
                        activeBuffer = Array(preRollRing[dropCount...])
                        activeStartSample = seedStart
                    } else {
                        activeBuffer.removeAll(keepingCapacity: true)
                        activeStartSample = totalSamplesPushed
                    }
                    inSpeech = true
                    samplesSincePartial = windowSamples
                } else {
                    activeBuffer.append(contentsOf: window)
                    samplesSincePartial += windowSamples
                }

                if activeBuffer.count >= maxUtteranceSamples {
                    let rolled = activeBuffer
                    events.append(.segment(utteranceID: utteranceID, audio: rolled))
                    utteranceID += 1
                    lastEmittedEndSample = max(lastEmittedEndSample, totalSamplesPushed)
                    activeBuffer.removeAll(keepingCapacity: true)
                    activeStartSample = totalSamplesPushed
                    samplesSincePartial = 0
                    // Keep inSpeech = true and do not reset Silero so continuous speech rolls over with zero gap.
                } else if samplesSincePartial >= partialIntervalSamples, !activeBuffer.isEmpty {
                    events.append(.partial(utteranceID: utteranceID, audio: activeBuffer))
                    samplesSincePartial = 0
                }
            }
        }

        if offset > 0 {
            trailingSubWindow.removeFirst(offset)
        }
        return events
    }

    mutating func flush(
        flushVad: ([Float]) -> [(startSample: Int64, samples: [Float])]
    ) -> [SttEndpointerEvent] {
        var events: [SttEndpointerEvent] = []
        let paddedWindow: [Float]
        if !trailingSubWindow.isEmpty {
            let realTail = trailingSubWindow
            if inSpeech {
                activeBuffer.append(contentsOf: realTail)
            }
            var padded = realTail
            if padded.count < windowSamples {
                padded.append(contentsOf: repeatElement(Float(0), count: windowSamples - padded.count))
            }
            paddedWindow = padded
            totalSamplesPushed += Int64(realTail.count)
            trailingSubWindow.removeAll(keepingCapacity: false)
        } else {
            paddedWindow = []
        }

        let vadSegments = flushVad(paddedWindow)
        for seg in vadSegments {
            emitClippedSegment(startSample: seg.startSample, samples: seg.samples, into: &events)
        }
        if !vadSegments.isEmpty {
            activeBuffer.removeAll(keepingCapacity: false)
        }

        if !activeBuffer.isEmpty {
            let activeEnd = activeStartSample + Int64(activeBuffer.count)
            let clippedStart = max(activeStartSample, lastEmittedEndSample)
            if activeEnd > clippedStart {
                let dropCount = Int(clippedStart - activeStartSample)
                let slice = dropCount > 0 ? Array(activeBuffer[dropCount...]) : activeBuffer
                if slice.count >= minFlushSamples, Self.rms(of: slice) >= minFlushRms {
                    events.append(.segment(utteranceID: utteranceID, audio: slice))
                    utteranceID += 1
                    lastEmittedEndSample = max(lastEmittedEndSample, activeEnd)
                }
            }
        }

        inSpeech = false
        activeBuffer.removeAll(keepingCapacity: false)
        preRollRing.removeAll(keepingCapacity: false)
        trailingSubWindow.removeAll(keepingCapacity: false)
        samplesSincePartial = 0
        return events
    }

    private mutating func emitClippedSegment(
        startSample: Int64,
        samples: [Float],
        into events: inout [SttEndpointerEvent]
    ) {
        guard startSample >= 0, !samples.isEmpty else { return }
        let segEnd = startSample + Int64(samples.count)
        let clippedStart = max(startSample, lastEmittedEndSample)
        guard segEnd > clippedStart else { return }
        let dropCount = Int(clippedStart - startSample)
        let slice = dropCount > 0 ? Array(samples[dropCount...]) : samples
        guard !slice.isEmpty else { return }
        events.append(.segment(utteranceID: utteranceID, audio: slice))
        utteranceID += 1
        lastEmittedEndSample = max(lastEmittedEndSample, segEnd)
    }

    static func rms(of samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSq: Double = 0
        for s in samples {
            let d = Double(s)
            sumSq += d * d
        }
        return Float(sqrt(sumSq / Double(samples.count)))
    }
}
