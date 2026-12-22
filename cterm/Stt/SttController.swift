import AVFoundation
import Foundation

/// Single app-wide `@MainActor` speech-to-text session owner.
/// Binds every session to `(sessionID, target)` with live target revalidation on every async boundary,
/// ordered drain-and-apply finalization on Stop and pane switching, and `--no-activate` hardware guard.
@MainActor
final class SttController {
    enum Target: Equatable {
        case tsp(paneID: MuxPaneID, surfaceId: String, surfaceIncarnation: UInt64, editorNodeId: String)
        case rawPane(paneID: MuxPaneID)

        var paneID: MuxPaneID {
            switch self {
            case .tsp(let paneID, _, _, _): return paneID
            case .rawPane(let paneID): return paneID
            }
        }
    }

    struct TargetCallbacks {
        let validateLiveTarget: () -> Bool
        let onStateChanged: (TspDictationUiState) -> Void
        let onPartial: (UInt64, String) -> Void
        let onSegment: (UInt64, String) -> Void
        let onSessionEnded: (UInt64, Bool) -> Void
    }

    private struct PendingStart {
        let target: Target
        let callbacks: TargetCallbacks
        let holdToken: UInt64?
    }

    private final class ActiveSession {
        let sessionID: UInt64
        let holdToken: UInt64?
        let target: Target
        let callbacks: TargetCallbacks
        var state: TspDictationUiState
        var startedAtUptime: TimeInterval = 0
        var latestLevel: CGFloat = 0
        var latestPartial: String = ""
        var committedUtteranceID: UInt64 = 0
        var setupTask: Task<Void, Never>?
        var finalizeTask: Task<Void, Never>?

        init(
            sessionID: UInt64,
            holdToken: UInt64?,
            target: Target,
            callbacks: TargetCallbacks,
            state: TspDictationUiState
        ) {
            self.sessionID = sessionID
            self.holdToken = holdToken
            self.target = target
            self.callbacks = callbacks
            self.state = state
        }
    }

    private let noActivate: Bool
    private let modelStore = SttModelStore()
    private let audioEngine = SttAudioEngine()
    private let worker = SttRecognizerWorker()

    private var nextSessionID: UInt64 = 1
    private var nextHoldToken: UInt64 = 1
    private var activeSession: ActiveSession?
    private var pendingStart: PendingStart?
    private var errorClearWorkItem: DispatchWorkItem?

    init(noActivate: Bool) {
        self.noActivate = noActivate
    }

    var activeTarget: Target? {
        activeSession?.target
    }

    func isActive(for paneID: MuxPaneID) -> Bool {
        activeSession?.target.paneID == paneID
    }

    @discardableResult
    func start(
        target: Target,
        callbacks: TargetCallbacks,
        isSpaceHold: Bool = false
    ) -> UInt64? {
        // Hardware / TCC guard under `--no-activate` (AGENTS.md desktop-guard & headless test safety).
        guard !noActivate else { return nil }
        guard callbacks.validateLiveTarget() else { return nil }

        let holdToken: UInt64? = isSpaceHold ? allocateHoldToken() : nil

        if activeSession != nil {
            pendingStart = PendingStart(target: target, callbacks: callbacks, holdToken: holdToken)
            finalizeActiveSession()
            return holdToken
        }

        beginSessionImmediately(target: target, callbacks: callbacks, holdToken: holdToken)
        return holdToken
    }

    func toggle(target: Target, callbacks: TargetCallbacks) {
        guard !noActivate else { return }
        if let active = activeSession, active.target == target {
            switch active.state {
            case .downloading, .starting:
                cancel()
            case .recording:
                stop()
            case .finalizing, .idle, .error:
                break
            }
            return
        }
        start(target: target, callbacks: callbacks, isSpaceHold: false)
    }

    func releaseSpaceHold(token: UInt64) {
        if pendingStart?.holdToken == token {
            pendingStart = nil
            return
        }
        guard let active = activeSession, active.holdToken == token else { return }
        switch active.state {
        case .downloading, .starting:
            cancel()
        case .recording:
            stop()
        case .finalizing, .idle, .error:
            break
        }
    }

    func stop() {
        pendingStart = nil
        finalizeActiveSession()
    }

    func cancel(expectedSessionID: UInt64? = nil) {
        if expectedSessionID == nil {
            pendingStart = nil
        }
        guard let active = activeSession else { return }
        if let expectedSessionID, active.sessionID != expectedSessionID { return }

        activeSession = nil
        active.setupTask?.cancel()
        active.finalizeTask?.cancel()
        _ = audioEngine.stop(flush: false)
        worker.cancelSession(sessionID: active.sessionID)
        active.callbacks.onSessionEnded(active.sessionID, true)
        active.callbacks.onStateChanged(.idle)
    }

    func settleAndDetachForSubmit(paneID: MuxPaneID) {
        if pendingStart?.target.paneID == paneID {
            pendingStart = nil
        }
        guard let active = activeSession, active.target.paneID == paneID else { return }
        activeSession = nil
        active.setupTask?.cancel()
        active.finalizeTask?.cancel()
        _ = audioEngine.stop(flush: false)
        worker.cancelSession(sessionID: active.sessionID)
        active.callbacks.onStateChanged(.idle)
    }

    func invalidateIfTargeting(paneID: MuxPaneID) {
        if pendingStart?.target.paneID == paneID {
            pendingStart = nil
        }
        guard let active = activeSession, active.target.paneID == paneID else { return }
        cancel(expectedSessionID: active.sessionID)
    }

    func invalidateIfTargeting(sessionID: UInt64) {
        guard let active = activeSession, active.sessionID == sessionID else { return }
        cancel(expectedSessionID: sessionID)
    }

    func shutdown() {
        errorClearWorkItem?.cancel()
        errorClearWorkItem = nil
        cancel()
        worker.shutdown()
    }

    // MARK: - Internal Session Lifecycle

    private func allocateHoldToken() -> UInt64 {
        let token = nextHoldToken
        nextHoldToken += 1
        return token
    }

    private func isCurrent(_ sessionID: UInt64) -> Bool {
        activeSession?.sessionID == sessionID
    }

    private func beginSessionImmediately(
        target: Target,
        callbacks: TargetCallbacks,
        holdToken: UInt64?
    ) {
        errorClearWorkItem?.cancel()
        errorClearWorkItem = nil

        let sid = nextSessionID
        nextSessionID += 1
        let session = ActiveSession(
            sessionID: sid,
            holdToken: holdToken,
            target: target,
            callbacks: callbacks,
            state: .starting
        )
        activeSession = session
        callbacks.onStateChanged(.starting)

        session.setupTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runSetup(for: session)
        }
    }

    private func runSetup(for session: ActiveSession) async {
        let sid = session.sessionID

        // 1. Microphone permission.
        let granted = await requestMicrophoneAccess()
        guard isCurrent(sid), !Task.isCancelled else { return }
        guard session.callbacks.validateLiveTarget() else {
            cancel(expectedSessionID: sid)
            return
        }
        guard granted else {
            failSession(session, message: "Microphone permission denied")
            return
        }

        // 2. Resolve / verify / download pinned models.
        let paths: SttResolvedModelPaths
        do {
            paths = try await modelStore.ensureModels { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self, let active = self.activeSession, active.sessionID == sid else { return }
                    guard active.callbacks.validateLiveTarget() else {
                        self.cancel(expectedSessionID: sid)
                        return
                    }
                    let state = TspDictationUiState.downloading(progress: progress)
                    active.state = state
                    active.callbacks.onStateChanged(state)
                }
            }
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent(sid) else { return }
            failSession(session, message: error.localizedDescription)
            return
        }

        guard isCurrent(sid), !Task.isCancelled else { return }
        guard session.callbacks.validateLiveTarget() else {
            cancel(expectedSessionID: sid)
            return
        }

        if case .downloading = session.state {
            session.state = .starting
            session.callbacks.onStateChanged(.starting)
        }

        // 3. Warm-load offline recognizer on background inference queue.
        do {
            try await worker.warmLoad(paths: paths)
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent(sid) else { return }
            failSession(session, message: error.localizedDescription)
            return
        }

        guard isCurrent(sid), !Task.isCancelled else { return }
        guard session.callbacks.validateLiveTarget() else {
            cancel(expectedSessionID: sid)
            return
        }

        // 4. Begin worker session and start audio capture + Silero VAD.
        worker.beginSession(
            sessionID: sid,
            onPartial: { [weak self] cbSid, uid, text in
                self?.handleWorkerPartial(sessionID: cbSid, utteranceID: uid, text: text)
            },
            onSegment: { [weak self] cbSid, uid, text in
                self?.handleWorkerSegment(sessionID: cbSid, utteranceID: uid, text: text)
            }
        )

        let workerRef = self.worker
        do {
            try audioEngine.start(
                vadModelPath: paths.sileroVad,
                onLevel: { [weak self] level in
                    Task { @MainActor [weak self] in
                        self?.handleAudioLevel(sessionID: sid, level: CGFloat(level))
                    }
                },
                onEvents: { events in
                    workerRef.enqueue(sessionID: sid, events: events)
                },
                onError: { [weak self] error in
                    Task { @MainActor [weak self] in
                        guard let self, let active = self.activeSession, active.sessionID == sid else { return }
                        self.failSession(active, message: error.localizedDescription)
                    }
                }
            )
        } catch {
            guard isCurrent(sid) else { return }
            worker.cancelSession(sessionID: sid)
            failSession(session, message: error.localizedDescription)
            return
        }

        session.startedAtUptime = ProcessInfo.processInfo.systemUptime
        session.latestLevel = 0
        session.latestPartial = ""
        let recording = TspDictationUiState.recording(
            level: 0,
            startedAtUptime: session.startedAtUptime,
            partialPreview: ""
        )
        session.state = recording
        session.callbacks.onStateChanged(recording)
    }

    private func finalizeActiveSession() {
        guard let active = activeSession else {
            launchPendingIfValid()
            return
        }

        switch active.state {
        case .downloading, .starting:
            activeSession = nil
            active.setupTask?.cancel()
            active.callbacks.onSessionEnded(active.sessionID, true)
            active.callbacks.onStateChanged(.idle)
            launchPendingIfValid()

        case .recording:
            active.state = .finalizing
            active.callbacks.onStateChanged(.finalizing)
            let finalEvents = audioEngine.stop(flush: true)
            let sid = active.sessionID
            active.finalizeTask = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.worker.finishSession(sessionID: sid, finalEvents: finalEvents)
                guard let stillActive = self.activeSession, stillActive.sessionID == sid else { return }
                self.activeSession = nil
                stillActive.callbacks.onSessionEnded(sid, false)
                stillActive.callbacks.onStateChanged(.idle)
                self.launchPendingIfValid()
            }

        case .finalizing:
            // Already draining; `pendingStart` (if any) will launch once `finalizeTask` completes.
            break

        case .idle, .error:
            activeSession = nil
            launchPendingIfValid()
        }
    }

    private func launchPendingIfValid() {
        guard activeSession == nil, let pending = pendingStart else { return }
        pendingStart = nil
        guard pending.callbacks.validateLiveTarget() else { return }
        beginSessionImmediately(
            target: pending.target,
            callbacks: pending.callbacks,
            holdToken: pending.holdToken
        )
    }

    private func handleAudioLevel(sessionID: UInt64, level: CGFloat) {
        guard let active = activeSession, active.sessionID == sessionID, active.state.isRecording else { return }
        guard active.callbacks.validateLiveTarget() else {
            cancel(expectedSessionID: sessionID)
            return
        }
        active.latestLevel = level
        let state = TspDictationUiState.recording(
            level: level,
            startedAtUptime: active.startedAtUptime,
            partialPreview: active.latestPartial
        )
        active.state = state
        active.callbacks.onStateChanged(state)
    }

    private func handleWorkerPartial(sessionID: UInt64, utteranceID: UInt64, text: String) {
        guard let active = activeSession, active.sessionID == sessionID else { return }
        guard active.callbacks.validateLiveTarget() else {
            cancel(expectedSessionID: sessionID)
            return
        }
        guard utteranceID > active.committedUtteranceID else { return }
        guard !text.isEmpty else { return }
        active.latestPartial = text
        if active.state.isRecording {
            let state = TspDictationUiState.recording(
                level: active.latestLevel,
                startedAtUptime: active.startedAtUptime,
                partialPreview: text
            )
            active.state = state
            active.callbacks.onStateChanged(state)
        }
        active.callbacks.onPartial(sessionID, text)
    }

    private func handleWorkerSegment(sessionID: UInt64, utteranceID: UInt64, text: String) {
        guard let active = activeSession, active.sessionID == sessionID else { return }
        guard active.callbacks.validateLiveTarget() else {
            cancel(expectedSessionID: sessionID)
            return
        }
        active.committedUtteranceID = max(active.committedUtteranceID, utteranceID)
        active.latestPartial = ""
        if active.state.isRecording {
            let state = TspDictationUiState.recording(
                level: active.latestLevel,
                startedAtUptime: active.startedAtUptime,
                partialPreview: ""
            )
            active.state = state
            active.callbacks.onStateChanged(state)
        }
        guard !text.isEmpty else { return }
        active.callbacks.onSegment(sessionID, text)
    }

    private func failSession(_ session: ActiveSession, message: String) {
        let sid = session.sessionID
        guard isCurrent(sid) else { return }
        activeSession = nil
        session.setupTask?.cancel()
        session.finalizeTask?.cancel()
        _ = audioEngine.stop(flush: false)
        worker.cancelSession(sessionID: sid)
        session.callbacks.onSessionEnded(sid, true)
        session.callbacks.onStateChanged(.error(message))

        errorClearWorkItem?.cancel()
        let clear = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.activeSession == nil, session.callbacks.validateLiveTarget() {
                session.callbacks.onStateChanged(.idle)
            }
            self.errorClearWorkItem = nil
        }
        errorClearWorkItem = clear
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: clear)
    }

    private func requestMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .denied, .restricted:
            return false
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        @unknown default:
            return false
        }
    }
}
