import CoreGraphics
import Foundation
import os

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
/// ~450 ms partial cadence, uninterrupted 20 s hard rollover (resetting native VAD
/// history to bound memory/work while keeping global sample offsets exact and
/// speech continuity gap-free), and trailing `< 512` sub-window flush.
nonisolated struct SttUtteranceTimeline: Sendable {
    static let sampleRate: Int = 16_000
    static let defaultWindowSamples: Int = 512
    static let defaultPreRollSamples: Int = 9_600         // 600 ms
    static let defaultPartialIntervalSamples: Int = 7_200 // 450 ms
    static let defaultMaxUtteranceSamples: Int = 320_000  // 20 s
    static let defaultMinFlushSamples: Int = 4_000        // 250 ms
    static let defaultMinFlushRms: Float = 0.003
    static let defaultPostRolloverGraceSamples: Int = 8_000 // 500 ms

    let windowSamples: Int
    let preRollSamples: Int
    let partialIntervalSamples: Int
    let maxUtteranceSamples: Int
    let minFlushSamples: Int
    let minFlushRms: Float
    let postRolloverGraceSamples: Int

    private(set) var totalSamplesPushed: Int64 = 0
    private(set) var vadTimelineBaseSample: Int64 = 0
    private(set) var lastEmittedEndSample: Int64 = 0
    private(set) var utteranceID: UInt64 = 1
    private(set) var inSpeech: Bool = false
    private(set) var activeStartSample: Int64 = 0
    private(set) var activeBuffer: [Float] = []
    private(set) var samplesSincePartial: Int = 0
    private(set) var preRollRing: [Float] = []
    private(set) var trailingSubWindow: [Float] = []
    private var postRolloverUnconfirmedSamples: Int?

    init(
        windowSamples: Int = SttUtteranceTimeline.defaultWindowSamples,
        preRollSamples: Int = SttUtteranceTimeline.defaultPreRollSamples,
        partialIntervalSamples: Int = SttUtteranceTimeline.defaultPartialIntervalSamples,
        maxUtteranceSamples: Int = SttUtteranceTimeline.defaultMaxUtteranceSamples,
        minFlushSamples: Int = SttUtteranceTimeline.defaultMinFlushSamples,
        minFlushRms: Float = SttUtteranceTimeline.defaultMinFlushRms,
        postRolloverGraceSamples: Int = SttUtteranceTimeline.defaultPostRolloverGraceSamples
    ) {
        self.windowSamples = windowSamples
        self.preRollSamples = preRollSamples
        self.partialIntervalSamples = partialIntervalSamples
        self.maxUtteranceSamples = maxUtteranceSamples
        self.minFlushSamples = minFlushSamples
        self.minFlushRms = minFlushRms
        self.postRolloverGraceSamples = postRolloverGraceSamples
    }

    mutating func appendAudio(
        _ samples: [Float],
        onHardRollover: () -> Void = {},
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
                    let globalStart = vadTimelineBaseSample + seg.startSample
                    emitClippedSegment(startSample: globalStart, samples: seg.samples, into: &events)
                }
                activeBuffer.removeAll(keepingCapacity: true)
                samplesSincePartial = 0
                inSpeech = false
                postRolloverUnconfirmedSamples = nil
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

                if let unconfirmed = postRolloverUnconfirmedSamples {
                    if vadResult.detected {
                        postRolloverUnconfirmedSamples = nil
                    } else {
                        let nextUnconfirmed = unconfirmed + windowSamples
                        if nextUnconfirmed >= postRolloverGraceSamples {
                            if activeBuffer.count >= minFlushSamples, Self.rms(of: activeBuffer) >= minFlushRms {
                                events.append(.segment(utteranceID: utteranceID, audio: activeBuffer))
                                utteranceID += 1
                                lastEmittedEndSample = max(lastEmittedEndSample, totalSamplesPushed)
                            }
                            activeBuffer.removeAll(keepingCapacity: true)
                            samplesSincePartial = 0
                            inSpeech = false
                            postRolloverUnconfirmedSamples = nil
                            continue
                        } else {
                            postRolloverUnconfirmedSamples = nextUnconfirmed
                        }
                    }
                }

                if activeBuffer.count >= maxUtteranceSamples {
                    let rolled = activeBuffer
                    events.append(.segment(utteranceID: utteranceID, audio: rolled))
                    utteranceID += 1
                    lastEmittedEndSample = max(lastEmittedEndSample, totalSamplesPushed)
                    activeBuffer.removeAll(keepingCapacity: true)
                    activeStartSample = totalSamplesPushed
                    samplesSincePartial = 0
                    // Reset native VAD history to bound memory & per-window copy work while
                    // rebasing subsequent VAD segment offsets and arming the post-rollover grace window.
                    vadTimelineBaseSample = totalSamplesPushed
                    postRolloverUnconfirmedSamples = 0
                    onHardRollover()
                } else if postRolloverUnconfirmedSamples == nil, samplesSincePartial >= partialIntervalSamples, !activeBuffer.isEmpty {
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
            let globalStart = vadTimelineBaseSample + seg.startSample
            emitClippedSegment(startSample: globalStart, samples: seg.samples, into: &events)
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
        postRolloverUnconfirmedSamples = nil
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

/// Pure-Swift background inference queue scheduler used by `SttRecognizerWorker`.
/// - Coalesces stale partials (at most 1 pending partial).
/// - Prioritizes finalized segments in strict FIFO order and NEVER silently drops a final:
///   hitting `maxQueuedSegments` signals an explicit overload failure instead of evicting speech.
/// - Retires `activeSessionID` on normal `finishSession` after all MainActor deliveries complete,
///   then schedules a generation-checked idle unload so normal Stop releases memory without
///   affecting a newer session.
nonisolated final class SttInferenceScheduler: @unchecked Sendable {
    private let inferenceQueue = DispatchQueue(label: "com.cmlad.cterm.stt.inference", qos: .userInitiated)
    private let maxQueuedSegments: Int
    private let idleUnloadSeconds: TimeInterval
    private let decodeAudio: @Sendable ([Float]) -> String
    private let unloadModel: @Sendable () -> Void

    private var idleUnloadWorkItem: DispatchWorkItem?

    private struct QueuedItem: Sendable {
        let sessionID: UInt64
        let utteranceID: UInt64
        let audio: [Float]
        let isFinal: Bool
    }

    private struct LockedState: Sendable {
        var activeSessionID: UInt64 = 0
        var unloadGeneration: UInt64 = 0
        var segmentQueue: [QueuedItem] = []
        var pendingPartial: QueuedItem?
        var isPumping: Bool = false
        var onPartial: (@MainActor @Sendable (UInt64, UInt64, String) -> Void)?
        var onSegment: (@MainActor @Sendable (UInt64, UInt64, String) -> Void)?
        var onOverload: (@MainActor @Sendable (UInt64) -> Void)?
        var deliveryTail: Task<Void, Never>?
    }

    private let state = OSAllocatedUnfairLock(initialState: LockedState())

    init(
        maxQueuedSegments: Int = 16,
        idleUnloadSeconds: TimeInterval = 300,
        decodeAudio: @escaping @Sendable ([Float]) -> String,
        unloadModel: @escaping @Sendable () -> Void
    ) {
        self.maxQueuedSegments = maxQueuedSegments
        self.idleUnloadSeconds = idleUnloadSeconds
        self.decodeAudio = decodeAudio
        self.unloadModel = unloadModel
    }

    func runOnInferenceQueue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        let generation: UInt64 = state.withLock { s in
            s.unloadGeneration &+= 1
            return s.unloadGeneration
        }
        return try await withCheckedThrowingContinuation { continuation in
            inferenceQueue.async {
                self.cancelIdleUnloadTimerOnQueue()
                do {
                    let result = try work()
                    let isIdle = self.state.withLock { $0.unloadGeneration == generation && $0.activeSessionID == 0 && !$0.isPumping }
                    if isIdle {
                        self.scheduleIdleUnloadOnQueue(generation: generation)
                    }
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func beginSession(
        sessionID: UInt64,
        onPartial: @escaping @MainActor @Sendable (UInt64, UInt64, String) -> Void,
        onSegment: @escaping @MainActor @Sendable (UInt64, UInt64, String) -> Void,
        onOverload: @escaping @MainActor @Sendable (UInt64) -> Void
    ) {
        state.withLock { s in
            s.unloadGeneration &+= 1
            s.activeSessionID = sessionID
            s.segmentQueue.removeAll(keepingCapacity: true)
            s.pendingPartial = nil
            s.onPartial = onPartial
            s.onSegment = onSegment
            s.onOverload = onOverload
        }
        inferenceQueue.async {
            self.cancelIdleUnloadTimerOnQueue()
        }
    }

    func enqueue(sessionID: UInt64, events: [SttEndpointerEvent]) {
        guard !events.isEmpty else { return }
        enum Action {
            case none
            case startPump
            case overload(@MainActor @Sendable (UInt64) -> Void)
        }
        let action: Action = state.withLock { s in
            guard s.activeSessionID == sessionID else { return .none }
            for ev in events {
                switch ev {
                case .segment(let uid, let audio):
                    if s.segmentQueue.count >= maxQueuedSegments {
                        let cb = s.onOverload
                        s.activeSessionID = 0
                        s.segmentQueue.removeAll(keepingCapacity: false)
                        s.pendingPartial = nil
                        s.onPartial = nil
                        s.onSegment = nil
                        s.onOverload = nil
                        if let cb {
                            return .overload(cb)
                        }
                        return .none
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
                return .startPump
            }
            return .none
        }
        switch action {
        case .none:
            break
        case .startPump:
            inferenceQueue.async { [weak self] in
                self?.pump()
            }
        case .overload(let cb):
            Task { @MainActor in
                cb(sessionID)
            }
            scheduleIdleUnloadIfIdle()
        }
    }

    func finishSession(sessionID: UInt64, finalEvents: [SttEndpointerEvent]) async {
        let shouldStartPump: Bool = state.withLock { s in
            guard s.activeSessionID == sessionID else { return false }
            s.pendingPartial = nil
            // Never evict flush segments on Stop.
            for ev in finalEvents {
                if case .segment(let uid, let audio) = ev {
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
                continuation.resume()
            }
        }

        // Await all MainActor deliveries scheduled for this session so finals apply before retiring.
        let tail = state.withLock { $0.deliveryTail }
        await tail?.value

        // Retire the matching session so the idle-unload timer can release the recognizer when idle.
        let shouldScheduleIdle: Bool = state.withLock { s in
            guard s.activeSessionID == sessionID else { return false }
            s.activeSessionID = 0
            s.segmentQueue.removeAll(keepingCapacity: false)
            s.pendingPartial = nil
            s.onPartial = nil
            s.onSegment = nil
            s.onOverload = nil
            return true
        }
        if shouldScheduleIdle {
            scheduleIdleUnloadIfIdle()
        }
    }

    func cancelSession(sessionID: UInt64) {
        state.withLock { s in
            if s.activeSessionID == sessionID {
                s.activeSessionID = 0
                s.segmentQueue.removeAll(keepingCapacity: false)
                s.pendingPartial = nil
                s.onPartial = nil
                s.onSegment = nil
                s.onOverload = nil
            }
        }
        scheduleIdleUnloadIfIdle()
    }

    func shutdown() {
        state.withLock { s in
            s.unloadGeneration &+= 1
            s.activeSessionID = 0
            s.segmentQueue.removeAll(keepingCapacity: false)
            s.pendingPartial = nil
            s.onPartial = nil
            s.onSegment = nil
            s.onOverload = nil
        }
        inferenceQueue.sync {
            self.cancelIdleUnloadTimerOnQueue()
            self.unloadModel()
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

            let text = decodeAudio(item.audio)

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

    private func cancelIdleUnloadTimerOnQueue() {
        idleUnloadWorkItem?.cancel()
        idleUnloadWorkItem = nil
    }

    private func scheduleIdleUnloadOnQueue(generation: UInt64) {
        cancelIdleUnloadTimerOnQueue()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let canUnload = self.state.withLock { s in
                s.unloadGeneration == generation && s.activeSessionID == 0 && !s.isPumping
            }
            guard canUnload else { return }
            self.unloadModel()
            self.idleUnloadWorkItem = nil
        }
        idleUnloadWorkItem = work
        inferenceQueue.asyncAfter(deadline: .now() + idleUnloadSeconds, execute: work)
    }

    private func scheduleIdleUnloadIfIdle() {
        let generation = state.withLock { $0.unloadGeneration }
        inferenceQueue.async { [weak self] in
            guard let self else { return }
            self.scheduleIdleUnloadOnQueue(generation: generation)
        }
    }
}

/// Pure-Swift `@MainActor` session handoff and retirement coordinator.
/// Ensures a single retirement path always consumes and revalidates `pendingStart` whether the
/// outgoing session finishes normally, fails, or is invalidated mid-finalization (e.g. pane closed).
@MainActor
final class SttSessionHandoffCoordinator<Target: Equatable> {
    struct Entry {
        let sessionID: UInt64
        let holdToken: UInt64?
        let target: Target
        var isFinalizing: Bool = false
    }

    struct Pending {
        let target: Target
        let holdToken: UInt64?
        let validate: () -> Bool
        let launch: (UInt64, UInt64?) -> Void
    }

    private var nextSessionID: UInt64 = 1
    private var nextHoldToken: UInt64 = 1
    private(set) var active: Entry?
    private(set) var pending: Pending?

    func allocateHoldToken() -> UInt64 {
        let t = nextHoldToken
        nextHoldToken += 1
        return t
    }

    func allocateSessionID() -> UInt64 {
        let s = nextSessionID
        nextSessionID += 1
        return s
    }

    func beginActive(target: Target, holdToken: UInt64?) -> Entry {
        let entry = Entry(sessionID: allocateSessionID(), holdToken: holdToken, target: target, isFinalizing: false)
        active = entry
        return entry
    }

    func markFinalizing(sessionID: UInt64) {
        if var cur = active, cur.sessionID == sessionID {
            cur.isFinalizing = true
            active = cur
        }
    }

    func queuePending(target: Target, holdToken: UInt64?, validate: @escaping () -> Bool, launch: @escaping (UInt64, UInt64?) -> Void) {
        pending = Pending(target: target, holdToken: holdToken, validate: validate, launch: launch)
    }

    func clearPending() {
        pending = nil
    }

    func clearPending(matching predicate: (Target) -> Bool) {
        if let p = pending, predicate(p.target) {
            pending = nil
        }
    }

    func releasePendingHold(token: UInt64) -> Bool {
        if pending?.holdToken == token {
            pending = nil
            return true
        }
        return false
    }

    /// Retires the active session (if it matches `expectedSessionID` or `expectedSessionID == nil`)
    /// and, when `launchPending` is true, immediately consumes and launches any still-valid pending start.
    @discardableResult
    func retireActive(
        expectedSessionID: UInt64? = nil,
        launchPending: Bool,
        onRetire: (Entry) -> Void
    ) -> Bool {
        guard let cur = active else {
            if launchPending {
                consumePendingIfValid()
            } else {
                pending = nil
            }
            return false
        }
        if let expectedSessionID, cur.sessionID != expectedSessionID {
            return false
        }
        active = nil
        onRetire(cur)
        if launchPending {
            consumePendingIfValid()
        } else {
            pending = nil
        }
        return true
    }

    func consumePendingIfValid() {
        guard active == nil, let next = pending else { return }
        pending = nil
        guard next.validate() else { return }
        let sid = allocateSessionID()
        active = Entry(sessionID: sid, holdToken: next.holdToken, target: next.target, isFinalizing: false)
        next.launch(sid, next.holdToken)
    }
}
