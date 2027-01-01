import AppKit

struct TspEditorDecor: Equatable {
    var from: Int
    var to: Int
    var styleTokens: [String]
    var isAtom: Bool
    var richAtomType: String?

    static func parse(_ value: TspValue?) -> [TspEditorDecor] {
        guard let arr = value?.arrayValue, !arr.isEmpty else { return [] }
        var out: [TspEditorDecor] = []
        out.reserveCapacity(arr.count)
        for item in arr {
            guard let from = item["from"]?.intValue,
                  let to = item["to"]?.intValue,
                  from >= 0, to > from else { continue }
            let rawStyle = item["s"]?.stringValue ?? ""
            let tokens = rawStyle.split(separator: " ").map(String.init)
            let isAtom = item["atom"]?.boolValue == true
            let richType = item["richAtom"]?["type"]?.stringValue
            out.append(TspEditorDecor(
                from: from,
                to: to,
                styleTokens: tokens,
                isAtom: isAtom,
                richAtomType: richType
            ))
        }
        return out
    }

    /// Shifts/prunes decorations optimistically across a local UTF-16 edit so styled tokens
    /// (e.g. skill chips) never flicker while waiting for `omp`'s echoed frame.
    static func adjusted(_ decors: [TspEditorDecor], replacingFrom from: Int, to: Int, insertedLen: Int) -> [TspEditorDecor] {
        guard !decors.isEmpty else { return [] }
        let delta = insertedLen - (to - from)
        var out: [TspEditorDecor] = []
        out.reserveCapacity(decors.count)
        for d in decors {
            if d.to <= from {
                out.append(d)
            } else if d.from >= to {
                out.append(TspEditorDecor(
                    from: d.from + delta,
                    to: d.to + delta,
                    styleTokens: d.styleTokens,
                    isAtom: d.isAtom,
                    richAtomType: d.richAtomType
                ))
            }
            // Overlapping ranges are dropped locally until the program sends authoritative decor.
        }
        return out
    }

    var resolvedForegroundColor: NSColor? {
        if richAtomType == "skill" || styleTokens.contains("customMessageLabel") {
            return TspPalette.skill
        }
        if styleTokens.contains("hide") {
            return NSColor.clear
        }
        for tok in styleTokens {
            if tok == "typo" { continue }
            if tok == "accent" { return TspPalette.link }
            if let c = TspPalette.tokenColor(tok) { return c }
        }
        return nil
    }

    var isStrong: Bool {
        styleTokens.contains("strong") || richAtomType == "skill"
    }

    var isItalic: Bool {
        styleTokens.contains("em")
    }

    var isTypo: Bool {
        styleTokens.contains("typo")
    }
}

/// Native AppKit `NSTextView` backing the TSP composer editor when `omp` advertises `"edit"` (§7.2).
final class TspEditorTextView: NSTextView {
    var activeSurfaceId: String?
    var activeNodeId: String?
    var canNativeUndo: Bool = false
    var allowBareExitCommand: Bool = false
    var hasCaretAnchoredOverlay: (() -> Bool)?
    var onAcceptAutocomplete: (() -> Bool)?
    var onSendOverlayArrow: ((_ isUp: Bool) -> Void)?
    var onEdit: ((_ sf: String, _ id: String, _ from: Int, _ to: Int, _ text: String, _ cursor: Int, _ len: Int) -> Void)?
    var onUndo: ((_ sf: String, _ id: String) -> Void)?
    var onHold: ((_ sf: String, _ id: String, _ key: String, _ on: Bool) -> Void)?
    var nativeSpaceHoldEnabled: Bool = false {
        didSet {
            if !nativeSpaceHoldEnabled, activeHold?.isNativeSpace == true {
                releaseActiveHold()
            }
        }
    }
    var onNativeSpaceHoldStart: ((_ surfaceId: String, _ nodeId: String) -> UInt64?)?
    var onNativeSpaceHoldEnd: ((_ token: UInt64) -> Void)?
    var onSettleDictationBeforeSubmit: (() -> Void)?
    var onDictationAnchorInvalidated: ((_ sessionID: UInt64) -> Void)?
    var holdKeys: [String] = [] {
        didSet {
            if let held = activeHold, !held.isNativeSpace, !holdKeys.contains(held.keyName) {
                releaseActiveHold()
            }
        }
    }
    var holdDurationSeconds: TimeInterval = 0.3
    var isLiveOmpInput: (() -> Bool)?
    var onTrayKeyDown: ((NSEvent) -> Bool)?
    var onExitTrayMode: (() -> Void)?
    var onForwardKey: ((NSEvent) -> Void)?
    var onSendRawPty: ((Data) -> Void)?
    var onDismissOverlays: (() -> Void)?
    var onForwardTerminalAction: ((TspTerminalMenuAction) -> Void)?
    var onPasteTextToTerminal: ((String) -> Void)?
    var onForwardPasteAction: (() -> Void)?
    var onLocalTypingActivity: (() -> Void)?
    var onPageScroll: ((Bool) -> Void)?
    /// Enter is about to submit a non-empty prompt (no caret-anchored popup open).
    var onSubmit: (() -> Void)?
    var onContentHeightChanged: (() -> Void)?
    var onDidBecomeFirstResponder: (() -> Void)?
    var onDidResignFirstResponder: (() -> Void)?
    var onDidDrop: (() -> Void)?

    private var isSyncingFromProgram = false
    private var isApplyingLocalEdit = false
    private var lastSyncedProgramText: String = ""
    private var lastSyncedProgramCursor: Int = 0
    private var lastSyncedProgramDecor: [TspEditorDecor] = []
    private var lastSyncedProgramGhost: String = ""
    private var lastSyncedNodeId: String?
    private var lastSyncedWasDockComposer = false
    private var lastEmittedCursor: Int = 0
    /// Texts omp will echo for edits sent but not yet acknowledged. Only one edit is in flight at a
    /// time: omp drops an `ev:edit` that arrives back-to-back with another, then rejects every later
    /// edit on the `len` mismatch, so the field silently diverges from what omp submits.
    private var pendingLocalExpectedTexts: [String] = []
    /// Earlier local texts whose retry budget expired while remote omp was busy (e.g. loading a
    /// resumed session). A late echo of one of these must re-diff instead of clobbering newer text.
    private var timedOutExpectedTexts: Set<String> = []
    /// Local changes (text or caret) made while an edit is in flight; sent as one edit on the ack.
    private var hasUnsentLocalEdit = false
    private var pendingEditRetries = 0
    private var pendingEditTimeout: DispatchWorkItem?
    /// Keys and pastes held until omp has applied every earlier edit, so they never overtake text.
    private var afterAckActions: [() -> Void] = []
    var pendingEditTimeoutSeconds: TimeInterval = 0.5
    private static let maxPendingEditRetries = 6
    private struct PreservedReloadDraft {
        let sameSurface: Bool
    }
    private var preservedReloadDraft: PreservedReloadDraft?
    private(set) var needsProgramResync: Bool = false
    private var selectionAnchor: Int?
    private var hasAppliedDecorAttributes = false
    private(set) var activeDecor: [TspEditorDecor] = []
    private(set) var ghostText: String = ""
    private struct ActiveHold {
        let keyCode: UInt16
        let surfaceId: String
        let nodeId: String
        let keyName: String
        let isNativeSpace: Bool
        var nativeHoldToken: UInt64?
        var timer: DispatchWorkItem?
        var insertedRange: NSRange?
    }
    private var activeHold: ActiveHold?
    private struct DictationAnchor {
        let sessionID: UInt64
        var startUtf16: Int
        var partialLen: Int
        var hasCommittedSegment: Bool
        /// Original selected text replaced by the first provisional partial (restored on Cancel or empty final).
        var replacedSelectionText: String?
    }
    private var dictationAnchor: DictationAnchor?
    private var isApplyingDictationEdit = false
    var hasActiveDictationAnchor: Bool { dictationAnchor != nil }
    /// True while `TspSurfaceView` transiently detaches and re-mounts the native editor box during a dock rebuild.
    var isReparenting = false

    @objc private func handleWindowOrAppResign(_ notification: Notification) {
        releaseActiveHold()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSApplication.didResignActiveNotification, object: nil)
        if !isReparenting {
            releaseActiveHold()
        }
        guard let window else { return }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWindowOrAppResign(_:)),
            name: NSWindow.didResignKeyNotification,
            object: window
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWindowOrAppResign(_:)),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )
    }

    override func resetCursorRects() {
        guard TabHostView.isViewInActiveTab(self) else {
            discardCursorRects()
            return
        }
        super.resetCursorRects()
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            onDidBecomeFirstResponder?()
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        if !isReparenting {
            releaseActiveHold()
            onDidResignFirstResponder?()
        }
        return super.resignFirstResponder()
    }

    func releaseActiveHold() {
        guard let held = activeHold else { return }
        activeHold = nil
        if let timer = held.timer {
            timer.cancel()
        } else if held.isNativeSpace {
            if let token = held.nativeHoldToken {
                onNativeSpaceHoldEnd?(token)
            }
        } else {
            let sf = held.surfaceId
            let id = held.nodeId
            let key = held.keyName
            whenEditsAcknowledged { [weak self] in
                self?.onHold?(sf, id, key, false)
            }
        }
    }

    private static func normalizeDictationText(_ raw: String) -> String {
        raw.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    private func needsLeadingSpace(at utf16Index: Int) -> Bool {
        guard utf16Index > 0 else { return false }
        let ns = string as NSString
        guard utf16Index <= ns.length else { return false }
        let prev = ns.character(at: utf16Index - 1)
        if let scalar = UnicodeScalar(prev), CharacterSet.whitespacesAndNewlines.contains(scalar) {
            return false
        }
        return true
    }

    private func invalidateDictationAnchorAndNotify() {
        guard let anchor = dictationAnchor else { return }
        dictationAnchor = nil
        onDictationAnchorInvalidated?(anchor.sessionID)
    }

    func applyDictationPartial(sessionID: UInt64, text: String) {
        applyDictationReplacement(sessionID: sessionID, text: text, isFinal: false)
    }

    func commitDictationFinal(sessionID: UInt64, text: String) {
        applyDictationReplacement(sessionID: sessionID, text: text, isFinal: true)
    }

    private func applyDictationReplacement(sessionID: UInt64, text: String, isFinal: Bool) {
        let normalized = Self.normalizeDictationText(text)
        let ns = string as NSString
        let nsLen = ns.length

        var anchor: DictationAnchor
        if let existing = dictationAnchor, existing.sessionID == sessionID {
            anchor = existing
        } else {
            guard !normalized.isEmpty else { return }
            let sel = selectedRange()
            let start = max(0, min(nsLen, sel.location))
            let len = max(0, min(nsLen - start, sel.length))
            let savedSelection = (!isFinal && len > 0) ? ns.substring(with: NSRange(location: start, length: len)) : nil
            anchor = DictationAnchor(
                sessionID: sessionID,
                startUtf16: start,
                partialLen: len,
                hasCommittedSegment: false,
                replacedSelectionText: savedSelection
            )
        }

        let start = max(0, min(nsLen, anchor.startUtf16))
        let replaceLen = max(0, min(nsLen - start, anchor.partialLen))
        let range = NSRange(location: start, length: replaceLen)

        if normalized.isEmpty {
            guard replaceLen > 0 || anchor.replacedSelectionText != nil else {
                if isFinal {
                    anchor.partialLen = 0
                    dictationAnchor = anchor
                }
                return
            }
            let restore = anchor.replacedSelectionText ?? ""
            let restoreLen = (restore as NSString).length
            isApplyingDictationEdit = true
            defer { isApplyingDictationEdit = false }
            if shouldChangeText(in: range, replacementString: restore) {
                replaceDictationText(in: range, with: restore)
                if anchor.replacedSelectionText != nil {
                    setSelectedRange(NSRange(location: start, length: restoreLen))
                    didChangeText()
                    dictationAnchor = nil
                } else {
                    setSelectedRange(NSRange(location: start, length: 0))
                    didChangeText()
                    anchor.startUtf16 = start
                    anchor.partialLen = 0
                    dictationAnchor = anchor
                }
            }
            return
        }

        let prefix = needsLeadingSpace(at: start) ? " " : ""
        let inserted = prefix + normalized
        let insertedLen = (inserted as NSString).length

        isApplyingDictationEdit = true
        defer { isApplyingDictationEdit = false }
        if shouldChangeText(in: range, replacementString: inserted) {
            replaceDictationText(in: range, with: inserted)
            let newEnd = start + insertedLen
            let caretRange = NSRange(location: newEnd, length: 0)
            setSelectedRange(caretRange)
            didChangeText()
            scrollRangeToVisible(caretRange)
            if isFinal {
                anchor.startUtf16 = newEnd
                anchor.partialLen = 0
                anchor.hasCommittedSegment = true
                anchor.replacedSelectionText = nil
            } else {
                anchor.startUtf16 = start
                anchor.partialLen = insertedLen
            }
            dictationAnchor = anchor
        }
    }

    func settleDictationAnchor(discardPartial: Bool) {
        guard let anchor = dictationAnchor else { return }
        dictationAnchor = nil
        guard discardPartial, (anchor.partialLen > 0 || anchor.replacedSelectionText != nil) else { return }
        let nsLen = (string as NSString).length
        let start = max(0, min(nsLen, anchor.startUtf16))
        let len = max(0, min(nsLen - start, anchor.partialLen))
        let restore = anchor.replacedSelectionText ?? ""
        guard len > 0 || !restore.isEmpty else { return }
        let range = NSRange(location: start, length: len)
        isApplyingDictationEdit = true
        defer { isApplyingDictationEdit = false }
        if shouldChangeText(in: range, replacementString: restore) {
            replaceDictationText(in: range, with: restore)
            if anchor.replacedSelectionText != nil {
                setSelectedRange(NSRange(location: start, length: (restore as NSString).length))
            } else {
                setSelectedRange(NSRange(location: start, length: 0))
            }
            didChangeText()
        }
    }

    private func replaceDictationText(in range: NSRange, with text: String) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: TspPalette.unscaledBodyFont(size: 14),
            .foregroundColor: TspPalette.fg,
            .paragraphStyle: TspPalette.bodyParagraphStyle(lineSpacing: 3),
        ]
        textStorage?.replaceCharacters(in: range, with: NSAttributedString(string: text, attributes: attrs))
        typingAttributes = attrs
    }

    /// Submits the composer as if the user pressed Return (settling active dictation and waiting for edit acks).
    func submitFromButton() {
        if let held = activeHold, held.isNativeSpace {
            held.timer?.cancel()
            activeHold = nil
        } else {
            releaseActiveHold()
        }
        settleDictationAnchor(discardPartial: false)
        onSettleDictationBeforeSubmit?()
        let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window?.windowNumber ?? 0,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: 36
        )
        whenEditsAcknowledged { [weak self] in
            guard let self else { return }
            if self.allowBareExitCommand,
               self.hasCaretAnchoredOverlay?() != true,
               self.string.trimmingCharacters(in: .whitespacesAndNewlines) == "exit",
               let sf = self.activeSurfaceId,
               let id = self.activeNodeId {
                let beforeLen = (self.string as NSString).length
                self.onEdit?(sf, id, 0, beforeLen, "/exit", 5, beforeLen)
            }
            if self.hasCaretAnchoredOverlay?() != true,
               !self.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.onSubmit?()
            }
            if let event {
                self.forwardKey(event)
            }
        }
    }

    func clearDictationAnchor(sessionID: UInt64?, discardPartial: Bool) {
        if let sessionID, dictationAnchor?.sessionID != sessionID { return }
        settleDictationAnchor(discardPartial: discardPartial)
    }

    func resetForNewSurface() {
        releaseActiveHold()
        invalidateDictationAnchorAndNotify()
        isSyncingFromProgram = true
        defer { isSyncingFromProgram = false }
        activeSurfaceId = nil
        activeNodeId = nil
        holdKeys = []
        lastSyncedNodeId = nil
        lastSyncedWasDockComposer = false
        lastSyncedProgramText = ""
        lastSyncedProgramCursor = 0
        lastSyncedProgramDecor = []
        lastSyncedProgramGhost = ""
        dropPendingEdits()
        timedOutExpectedTexts.removeAll()
        preservedReloadDraft = nil
        afterAckActions.removeAll()
        needsProgramResync = false
        activeDecor = []
        hasAppliedDecorAttributes = false
        ghostText = ""
        lastEmittedCursor = 0

        selectionAnchor = nil
        if !string.isEmpty {
            string = ""
        }
        applyDefaultTypingAttributes()
        setSelectedRange(NSRange(location: 0, length: 0))
    }

    /// Resets program sync state for a surface reload (lazy header resync or inline `omp.session`
    /// reload) while preserving the user's in-progress dock composer text so it is re-synced once
    /// the reloaded dock editor mounts.
    func prepareForSurfaceReload(sameSurface: Bool) {
        releaseActiveHold()
        invalidateDictationAnchorAndNotify()
        isSyncingFromProgram = true
        defer { isSyncingFromProgram = false }
        preservedReloadDraft = PreservedReloadDraft(sameSurface: sameSurface)
        activeSurfaceId = nil
        activeNodeId = nil
        holdKeys = []
        lastSyncedNodeId = nil
        lastSyncedWasDockComposer = false
        lastSyncedProgramText = ""
        lastSyncedProgramCursor = 0
        lastSyncedProgramDecor = []
        lastSyncedProgramGhost = ""
        dropPendingEdits()
        timedOutExpectedTexts.removeAll()
        afterAckActions.removeAll()
        needsProgramResync = false
        activeDecor = []
        hasAppliedDecorAttributes = false
        ghostText = ""
        lastEmittedCursor = 0
        selectionAnchor = nil
        applyDefaultTypingAttributes()
    }

    func syncFromProgram(
        surfaceId: String,
        nodeId: String,
        text: String,
        cursorUtf16: Int,
        decor: [TspEditorDecor] = [],
        ghost: String = "",
        holdKeys: [String] = [],
        isDockComposer: Bool = false
    ) {
        if activeSurfaceId != surfaceId || activeNodeId != nodeId {
            releaseActiveHold()
        }
        activeSurfaceId = surfaceId
        activeNodeId = nodeId
        self.holdKeys = holdKeys
        let clampedCursor = max(0, min((text as NSString).length, cursorUtf16))

        defer { resumeIfAcknowledged() }

        if let preserved = preservedReloadDraft {
            preservedReloadDraft = nil
            if isDockComposer && !string.isEmpty && (preserved.sameSurface || text.isEmpty) {
                lastSyncedNodeId = nodeId
                lastSyncedWasDockComposer = true
                lastSyncedProgramText = text
                lastSyncedProgramCursor = clampedCursor
                lastSyncedProgramDecor = decor
                lastSyncedProgramGhost = ghost
                needsProgramResync = false
                isSyncingFromProgram = true
                activeDecor = decor
                ghostText = ghost
                applyDefaultTypingAttributes()
                isSyncingFromProgram = false
                onContentHeightChanged?()
                if string != text {
                    hasUnsentLocalEdit = true
                }
                return
            }
        }

        let nodeChanged = (nodeId != lastSyncedNodeId)
        if nodeChanged {
            if isDockComposer && lastSyncedWasDockComposer && text.isEmpty && !string.isEmpty {
                dropPendingEdits()
                timedOutExpectedTexts.removeAll()
                lastSyncedNodeId = nodeId
                lastSyncedWasDockComposer = true
                lastSyncedProgramText = ""
                lastSyncedProgramCursor = clampedCursor
                lastSyncedProgramDecor = decor
                lastSyncedProgramGhost = ghost
                needsProgramResync = false
                isSyncingFromProgram = true
                activeDecor = decor
                ghostText = ghost
                applyDefaultTypingAttributes()
                isSyncingFromProgram = false
                onContentHeightChanged?()
                hasUnsentLocalEdit = true
                return
            }
            dropPendingEdits()
            timedOutExpectedTexts.removeAll()
        }
        let previousProgramText = lastSyncedProgramText
        let decorChanged = (decor != lastSyncedProgramDecor)
        let ghostChanged = (ghost != lastSyncedProgramGhost)
        // If omp cleared the editor (e.g. post-submit draft reset) while local text is non-empty,
        // never let a stale earlier "" in pendingLocalExpectedTexts suppress the clear. Only treat
        // empty text as a clear when omp actually transitioned from non-empty text; otherwise an
        // unrelated dock/footer render while the first remote edit is still in flight wipes typing.
        let programTextChanged = (text != previousProgramText)
        let programClearedEditor = text.isEmpty
            && !previousProgramText.isEmpty
            && !string.isEmpty
            && pendingLocalExpectedTexts.last != ""
        if programClearedEditor {
            dropPendingEdits()
            timedOutExpectedTexts.removeAll()
        }
        let programChanged = nodeChanged
            || programTextChanged
            || (clampedCursor != lastSyncedProgramCursor)
            || decorChanged
            || ghostChanged
            || needsProgramResync
        guard programChanged else { return }
        guard !hasMarkedText() else {
            needsProgramResync = true
            return
        }

        // Never clobber newer local keystrokes with an intermediate in-flight echo (or a
        // follow-up ghost/decor frame for an already-acked older text) from omp.
        if hasUnackedEdits {
            if pendingLocalExpectedTexts.contains(text) {
                // Any retries queued after this echo were sent against an older base `len` and
                // will be rejected by omp; clear them and re-diff from `text` if local is ahead.
                pendingLocalExpectedTexts.removeAll()
                timedOutExpectedTexts.removeAll()
                pendingEditRetries = 0
                if string != text {
                    hasUnsentLocalEdit = true
                }
                if hasUnackedEdits {
                    lastSyncedNodeId = nodeId
                    lastSyncedWasDockComposer = isDockComposer
                    lastSyncedProgramText = text
                    lastSyncedProgramCursor = clampedCursor
                    lastSyncedProgramDecor = decor
                    lastSyncedProgramGhost = ghost
                    return
                }
            } else if !nodeChanged && !programTextChanged {
                return
            }
        } else if !nodeChanged && !programClearedEditor && string != text && timedOutExpectedTexts.contains(text) {
            // Remote omp finally echoed an earlier edit whose retry window expired while loading;
            // adopt it as the new base and re-diff the remaining local typing instead of wiping it.
            timedOutExpectedTexts.remove(text)
            lastSyncedNodeId = nodeId
            lastSyncedWasDockComposer = isDockComposer
            lastSyncedProgramText = text
            lastSyncedProgramCursor = clampedCursor
            lastSyncedProgramDecor = decor
            lastSyncedProgramGhost = ghost
            hasUnsentLocalEdit = true
            return
        }

        if string == text {
            timedOutExpectedTexts.removeAll()
        }
        let wasNeedsProgramResync = needsProgramResync
        needsProgramResync = false
        lastSyncedNodeId = nodeId
        lastSyncedWasDockComposer = isDockComposer
        lastSyncedProgramText = text
        lastSyncedProgramCursor = clampedCursor
        lastSyncedProgramDecor = decor
        lastSyncedProgramGhost = ghost

        let currentText = string
        let currentSel = selectedRange()
        let allowTextOverwrite = nodeChanged || programTextChanged || wasNeedsProgramResync
        let textChanged = allowTextOverwrite && (currentText != text)
        let cursorChanged = (textChanged || currentText == text)
            && !(currentSel.length == 0 && currentSel.location == clampedCursor)
        let localDecorChanged = (activeDecor != decor)
        let localGhostChanged = (ghostText != ghost)

        if !textChanged && !cursorChanged && !localDecorChanged && !localGhostChanged {
            return
        }

        if nodeChanged || programClearedEditor || textChanged {
            invalidateDictationAnchorAndNotify()
        }

        isSyncingFromProgram = true
        defer { isSyncingFromProgram = false }
        activeDecor = decor
        ghostText = ghost
        if textChanged {
            dropPendingEdits()
            string = text
            applyDefaultTypingAttributes()
            onContentHeightChanged?()
        } else if localDecorChanged {
            applyDefaultTypingAttributes()
        } else if localGhostChanged {
            needsDisplay = true
            onContentHeightChanged?()
        }
        if textChanged || cursorChanged {
            setSelectedRange(NSRange(location: clampedCursor, length: 0))
            lastEmittedCursor = clampedCursor
        }
    }

    func applyDefaultTypingAttributes() {
        let baseFont = TspPalette.unscaledBodyFont(size: 14)
        let para = TspPalette.bodyParagraphStyle(lineSpacing: 3)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .foregroundColor: TspPalette.fg,
            .paragraphStyle: para,
        ]
        typingAttributes = attrs
        let savedClipOrigin = enclosingScrollView?.contentView.bounds.origin
        if let storage = textStorage, storage.length > 0 {
            let fullRange = NSRange(location: 0, length: storage.length)
            var appliedAnyDecor = false
            storage.beginEditing()
            storage.removeAttribute(.underlineStyle, range: fullRange)
            storage.removeAttribute(.underlineColor, range: fullRange)
            storage.addAttributes(attrs, range: fullRange)
            for d in activeDecor {
                let start = max(0, min(storage.length, d.from))
                let end = max(start, min(storage.length, d.to))
                guard end > start else { continue }
                let range = NSRange(location: start, length: end - start)
                var dAttrs: [NSAttributedString.Key: Any] = [:]
                if let fg = d.resolvedForegroundColor {
                    dAttrs[.foregroundColor] = fg
                }
                if d.isStrong || d.isItalic {
                    var font = TspPalette.unscaledBodyFont(size: 14, weight: d.isStrong ? .semibold : .light)
                    if d.isItalic {
                        font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
                    }
                    dAttrs[.font] = font
                }
                if d.isTypo {
                    dAttrs[.underlineStyle] = TspPalette.typoUnderlineStyle
                    dAttrs[.underlineColor] = TspPalette.typoUnderline
                }
                if !dAttrs.isEmpty {
                    appliedAnyDecor = true
                    storage.addAttributes(dAttrs, range: range)
                }
            }
            storage.endEditing()
            hasAppliedDecorAttributes = appliedAnyDecor
        } else {
            hasAppliedDecorAttributes = false
        }
        reserveInlineSymbolAdvances()
        refreshAttachmentGlyphStyling()
        if let scrollView = enclosingScrollView, let savedClipOrigin,
           abs(scrollView.contentView.bounds.origin.y - savedClipOrigin.y) > 0.5 {
            let docH = bounds.height
            let clipH = scrollView.contentView.bounds.height
            let maxY = max(0, docH - clipH)
            let clampedY = min(max(0, savedClipOrigin.y), maxY)
            scrollView.contentView.scroll(to: NSPoint(x: savedClipOrigin.x, y: clampedY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    private func decorColor(at utf16Index: Int) -> NSColor? {
        for d in activeDecor where utf16Index >= d.from && utf16Index < d.to {
            if let c = d.resolvedForegroundColor {
                return c
            }
        }
        return nil
    }

    /// Hides Nerd Font PUA icons (`\u{F0EB}` skill lightbulb, `\u{F03E}`, `\u{F15C}`, `\u{F008}`, `\u{F023}`)
    /// via `NSLayoutManager` temporary attributes and lets `draw(_:)` paint crisp SF Symbols in place.
    func refreshAttachmentGlyphStyling() {
        guard let lm = layoutManager else { return }
        let ns = string as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        guard fullRange.length > 0 else {
            needsDisplay = true
            return
        }
        lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: fullRange)
        for idx in 0..<ns.length {
            let u = ns.character(at: idx)
            guard TspTextFormatter.inlineSymbolName(forUtf16: u) != nil else { continue }
            lm.addTemporaryAttributes([.foregroundColor: NSColor.clear], forCharacterRange: NSRange(location: idx, length: 1))
            if u != 0xF0EB {
                // Tint immediately following ` #12` attachment token when not already styled by decor.
                var scan = idx + 1
                while scan < ns.length && ns.character(at: scan) == 0x20 { scan += 1 }
                if scan < ns.length && ns.character(at: scan) == 0x23 /* '#' */ {
                    var numEnd = scan + 1
                    while numEnd < ns.length {
                        let d = ns.character(at: numEnd)
                        if d >= 0x30 && d <= 0x39 { numEnd += 1 } else { break }
                    }
                    if numEnd > scan + 1 {
                        let refTint = decorColor(at: scan) ?? TspPalette.accent
                        lm.addTemporaryAttributes(
                            [.foregroundColor: refTint],
                            forCharacterRange: NSRange(location: scan, length: numEnd - scan)
                        )
                    }
                }
            }
        }
        needsDisplay = true
    }

    private static let inlineSymbolPadding: CGFloat = 3

    private static func inlineSymbolHeight(isSkill: Bool) -> CGFloat { isSkill ? 14 : 13 }

    private static func inlineSymbolConfiguration(isSkill: Bool) -> NSImage.SymbolConfiguration {
        NSImage.SymbolConfiguration(pointSize: inlineSymbolHeight(isSkill: isSkill), weight: isSkill ? .medium : .regular)
    }

    private static func inlineSymbolSize(forUtf16 u: unichar) -> NSSize? {
        guard let symName = TspTextFormatter.inlineSymbolName(forUtf16: u),
              let rawSym = NSImage(systemSymbolName: symName, accessibilityDescription: nil) else { return nil }
        let isSkill = (u == 0xF0EB)
        let img = rawSym.withSymbolConfiguration(inlineSymbolConfiguration(isSkill: isSkill)) ?? rawSym
        let h = inlineSymbolHeight(isSkill: isSkill)
        let w = img.size.height > 0 ? (img.size.width / img.size.height) * h : h
        return NSSize(width: w, height: h)
    }

    /// Drawn icon width plus `inlineSymbolPadding` on each side.
    private static func inlineSymbolAdvance(forUtf16 u: unichar) -> CGFloat? {
        guard let size = inlineSymbolSize(forUtf16: u) else { return nil }
        return size.width + inlineSymbolPadding * 2
    }

    /// Computes the draw rect for an inline PUA icon anchored to its line's typographic baseline
    /// (`capHeight / 2` above baseline) rather than `lineFragmentRect.midY`, which includes
    /// `paragraphStyle.lineSpacing` on non-last lines and shifts icons downward once text wraps.
    func inlineSymbolDrawRect(
        forCharacterAt idx: Int,
        baseFont: NSFont = TspPalette.unscaledBodyFont(size: 14)
    ) -> NSRect? {
        guard let lm = layoutManager, let tc = textContainer else { return nil }
        let ns = string as NSString
        guard idx >= 0, idx < ns.length else { return nil }
        guard let size = Self.inlineSymbolSize(forUtf16: ns.character(at: idx)) else { return nil }
        let charRange = NSRange(location: idx, length: 1)
        lm.ensureLayout(forCharacterRange: charRange)
        let glyphRange = lm.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
        guard glyphRange.length > 0 else { return nil }
        let origin = textContainerOrigin
        let glyphRect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
        let glyphIdx = glyphRange.location
        let lineRect = lm.lineFragmentRect(forGlyphAt: glyphIdx, effectiveRange: nil)
        let lineBaseline = origin.y + lineRect.minY + lm.location(forGlyphAt: glyphIdx).y
        let centerY = lineBaseline - baseFont.capHeight / 2
        return NSRect(
            x: origin.x + glyphRect.midX - size.width / 2,
            y: centerY - size.height / 2,
            width: size.width,
            height: size.height
        )
    }

    /// Kerns each hidden PUA icon glyph so its advance fits the SF Symbol `draw(_:)` paints over it;
    /// the fallback glyph is narrower, so the icon otherwise overlaps neighbours or clips at line start.
    private func reserveInlineSymbolAdvances() {
        guard let storage = textStorage, storage.length > 0 else { return }
        let ns = storage.string as NSString
        storage.beginEditing()
        storage.removeAttribute(.kern, range: NSRange(location: 0, length: storage.length))
        for idx in 0..<ns.length {
            let u = ns.character(at: idx)
            guard let advance = Self.inlineSymbolAdvance(forUtf16: u) else { continue }
            let range = NSRange(location: idx, length: 1)
            let natural = storage.attributedSubstring(from: range).size().width
            let kern = advance - natural
            if kern > 0 {
                storage.addAttribute(.kern, value: kern, range: range)
            }
        }
        storage.endEditing()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let ns = string as NSString

        if ns.length > 0 {
            let baseFont = TspPalette.unscaledBodyFont(size: 14)
            for idx in 0..<ns.length {
                let u = ns.character(at: idx)
                guard let symName = TspTextFormatter.inlineSymbolName(forUtf16: u) else { continue }
                guard let drawRect = inlineSymbolDrawRect(forCharacterAt: idx, baseFont: baseFont) else { continue }
                guard drawRect.intersects(dirtyRect) else { continue }
                guard let rawSym = NSImage(systemSymbolName: symName, accessibilityDescription: nil) else { continue }
                let isSkill = (u == 0xF0EB)
                let tint = decorColor(at: idx) ?? (isSkill ? TspPalette.skill : TspPalette.accent)
                let cfg = Self.inlineSymbolConfiguration(isSkill: isSkill)
                    .applying(.init(paletteColors: [tint]))
                let img = rawSym.withSymbolConfiguration(cfg) ?? rawSym
                img.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: true, hints: nil)
            }
        }

        // Draw inline ghost predictive text at the caret when at end of line/buffer.
        if let drawRect = ghostTextDrawRect() {
            let para = TspPalette.bodyParagraphStyle(lineSpacing: 3)
            let ghostAttrs: [NSAttributedString.Key: Any] = [
                .font: TspPalette.unscaledBodyFont(size: 14),
                .foregroundColor: TspPalette.dim,
                .paragraphStyle: para,
            ]
            let singleLineGhost = ghostText.replacingOccurrences(of: "\n", with: " ↵ ")
            (singleLineGhost as NSString).draw(
                with: drawRect,
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                attributes: ghostAttrs
            )
        }
    }

    func ghostTextDrawRect() -> NSRect? {
        guard !ghostText.isEmpty, !hasMarkedText(), isCaretAtEndOfLine,
              let lm = layoutManager, let tc = textContainer else {
            return nil
        }
        let ns = string as NSString
        let origin = textContainerOrigin
        let caret = selectedRange().location
        let ghostFont = TspPalette.unscaledBodyFont(size: 14)
        let singleLineH = max(20, ceil(lm.defaultLineHeight(for: ghostFont)))
        var drawX = origin.x
        var drawY = origin.y
        var lineH = singleLineH
        if ns.length > 0 && caret > 0 && caret <= ns.length {
            lm.ensureLayout(forCharacterRange: NSRange(location: 0, length: caret))
            if ns.character(at: caret - 1) == 0x0A {
                let extra = lm.extraLineFragmentRect
                if extra.height > 0 {
                    drawX = origin.x + extra.minX
                    drawY = origin.y + extra.minY
                    lineH = max(singleLineH, extra.height)
                } else {
                    let prevGlyph = lm.glyphIndexForCharacter(at: caret - 1)
                    if prevGlyph < lm.numberOfGlyphs {
                        let lineRect = lm.lineFragmentRect(forGlyphAt: prevGlyph, effectiveRange: nil)
                        drawX = origin.x + lineRect.minX
                        drawY = origin.y + lineRect.maxY
                        lineH = singleLineH
                    }
                }
            } else {
                let prevGlyph = lm.glyphIndexForCharacter(at: caret - 1)
                if prevGlyph < lm.numberOfGlyphs {
                    let lineRect = lm.lineFragmentRect(forGlyphAt: prevGlyph, effectiveRange: nil)
                    let usedRect = lm.lineFragmentUsedRect(forGlyphAt: prevGlyph, effectiveRange: nil)
                    let prevRect = lm.boundingRect(forGlyphRange: NSRange(location: prevGlyph, length: 1), in: tc)
                    drawX = origin.x + max(usedRect.maxX, prevRect.maxX)
                    // Align ghost text baseline with the actual line baseline: hidden PUA icons
                    // (skills, images, attachments) resolve to a fallback font with a taller ascender
                    // that shifts the line's baseline down inside `lineRect`.
                    let lineBaseline = lineRect.minY + lm.location(forGlyphAt: prevGlyph).y
                    let ghostBaselineOffset = lm.defaultBaselineOffset(for: ghostFont)
                    drawY = origin.y + lineBaseline - ghostBaselineOffset
                    lineH = singleLineH
                }
            }
        }
        let maxRight = origin.x + max(0, tc.containerSize.width - 2)
        let availW = max(0, maxRight - drawX)
        guard availW > 4 else { return nil }
        return NSRect(x: drawX, y: drawY, width: availW, height: lineH)
    }

    var isCaretAtEndOfLine: Bool {
        let sel = selectedRange()
        guard sel.length == 0 else { return false }
        let ns = string as NSString
        return sel.location >= ns.length || ns.character(at: sel.location) == 0x0A
    }

    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        guard super.shouldChangeText(in: affectedCharRange, replacementString: replacementString) else {
            return false
        }
        guard !isSyncingFromProgram else {
            return true
        }
        if !isApplyingLocalEdit && !isApplyingDictationEdit && dictationAnchor != nil {
            invalidateDictationAnchorAndNotify()
        }
        // Never allow attributed-only (`replacementString == nil`) local mutations to desync
        // `nativeEditorView` from `omp`'s authoritative buffer without emitting `ev:edit`.
        guard let rawReplacement = replacementString else {
            return false
        }
        guard let sf = activeSurfaceId,
              let id = activeNodeId else {
            return true
        }
        let replacement = rawReplacement
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let beforeLen = (string as NSString).length
        let from = affectedCharRange.location
        let to = affectedCharRange.location + affectedCharRange.length
        let insertedLen = (replacement as NSString).length
        let newCursor = from + insertedLen
        let updatedText = (string as NSString).replacingCharacters(in: affectedCharRange, with: replacement)
        activeDecor = TspEditorDecor.adjusted(activeDecor, replacingFrom: from, to: to, insertedLen: insertedLen)
        if from == beforeLen && to == beforeLen && !replacement.isEmpty && ghostText.hasPrefix(replacement) {
            ghostText.removeFirst(replacement.count)
        } else {
            ghostText = ""
        }
        isApplyingLocalEdit = true
        lastEmittedCursor = newCursor
        onLocalTypingActivity?()
        if hasUnackedEdits {
            hasUnsentLocalEdit = true
        } else {
            pendingLocalExpectedTexts.append(updatedText)
            armPendingEditTimeout()
            let base = lastSyncedProgramText as NSString
            if base.isEqual(to: string) {
                onEdit?(sf, id, from, to, replacement, newCursor, beforeLen)
            } else {
                let span = Self.editSpan(from: base, to: updatedText as NSString)
                onEdit?(sf, id, span.from, span.to, span.text, newCursor, base.length)
            }
        }
        return true
    }

    private var hasUnackedEdits: Bool {
        !pendingLocalExpectedTexts.isEmpty || hasUnsentLocalEdit
    }

    /// Forget unacknowledged edits; omp's next text is authoritative.
    private func dropPendingEdits() {
        pendingLocalExpectedTexts.removeAll()
        hasUnsentLocalEdit = false
        pendingEditRetries = 0
        pendingEditTimeout?.cancel()
        pendingEditTimeout = nil
    }

    /// Runs `action` once omp has applied every earlier local edit.
    func whenEditsAcknowledged(_ action: @escaping () -> Void) {
        if !hasUnackedEdits && string != lastSyncedProgramText {
            sendLocalEditSinceAck()
        }
        if hasUnackedEdits || !afterAckActions.isEmpty {
            afterAckActions.append(action)
        } else {
            action()
        }
    }

    /// Called after each program sync. Once the in-flight edit is acknowledged, sends the local
    /// changes made meanwhile, or runs the held actions. Deferred out of the render pass.
    private func resumeIfAcknowledged() {
        guard pendingLocalExpectedTexts.isEmpty else { return }
        pendingEditTimeout?.cancel()
        pendingEditTimeout = nil
        guard hasUnsentLocalEdit || !afterAckActions.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            self?.sendUnsentEditOrRunActions()
        }
    }

    private func sendUnsentEditOrRunActions() {
        guard pendingLocalExpectedTexts.isEmpty else { return }
        if hasUnsentLocalEdit {
            sendLocalEditSinceAck()
            guard pendingLocalExpectedTexts.isEmpty else { return }
        }
        let actions = afterAckActions
        afterAckActions.removeAll()
        actions.forEach { $0() }
    }

    /// Sends the difference between omp's last acknowledged text and the local text as one edit.
    private func sendLocalEditSinceAck() {
        hasUnsentLocalEdit = false
        guard let sf = activeSurfaceId, let id = activeNodeId else {
            dropPendingEdits()
            return
        }
        let base = lastSyncedProgramText as NSString
        let local = string as NSString
        let cursor = min(selectedRange().location, local.length)
        lastEmittedCursor = cursor
        guard !base.isEqual(to: string) else {
            dropPendingEdits()
            if cursor != lastSyncedProgramCursor {
                onEdit?(sf, id, cursor, cursor, "", cursor, base.length)
            }
            return
        }
        let span = Self.editSpan(from: base, to: local)
        if pendingLocalExpectedTexts.last != string {
            pendingLocalExpectedTexts.append(string)
        }
        armPendingEditTimeout()
        onEdit?(sf, id, span.from, span.to, span.text, cursor, base.length)
    }

    private func armPendingEditTimeout() {
        pendingEditTimeout?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.pendingEditTimedOut()
        }
        pendingEditTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + pendingEditTimeoutSeconds, execute: work)
    }

    /// No echo for the in-flight edit: omp may have dropped it. Resend everything since the last
    /// ack; if omp did apply the earlier edit, the stale `len` makes it ignore the resend.
    private func pendingEditTimedOut() {
        pendingEditTimeout = nil
        guard !pendingLocalExpectedTexts.isEmpty else { return }
        guard pendingEditRetries < Self.maxPendingEditRetries else {
            timedOutExpectedTexts.formUnion(pendingLocalExpectedTexts)
            dropPendingEdits()
            sendUnsentEditOrRunActions()
            return
        }
        pendingEditRetries += 1
        sendLocalEditSinceAck()
        if pendingLocalExpectedTexts.isEmpty {
            sendUnsentEditOrRunActions()
        }
    }

    /// Smallest UTF-16 replacement turning `old` into `new`, never splitting a surrogate pair.
    static func editSpan(from old: NSString, to new: NSString) -> (from: Int, to: Int, text: String) {
        let oldLen = old.length
        let newLen = new.length
        var prefix = 0
        while prefix < min(oldLen, newLen), old.character(at: prefix) == new.character(at: prefix) {
            prefix += 1
        }
        if prefix > 0, CFStringIsSurrogateHighCharacter(old.character(at: prefix - 1)) {
            prefix -= 1
        }
        var suffix = 0
        while suffix < min(oldLen, newLen) - prefix,
              old.character(at: oldLen - 1 - suffix) == new.character(at: newLen - 1 - suffix) {
            suffix += 1
        }
        if suffix > 0, CFStringIsSurrogateLowCharacter(old.character(at: oldLen - suffix)) {
            suffix -= 1
        }
        let text = new.substring(with: NSRange(location: prefix, length: newLen - suffix - prefix))
        return (prefix, oldLen - suffix, text)
    }

    override func deleteBackward(_ sender: Any?) {
        let sel = selectedRange()
        if sel.length == 0, sel.location > 0, !hasMarkedText() {
            let loc = sel.location
            let len = (string as NSString).length
            if let atom = activeDecor.first(where: { $0.isAtom && $0.from < loc && loc <= $0.to }) {
                let start = max(0, min(len, atom.from))
                let end = max(start, min(len, atom.to))
                if end > start {
                    let atomRange = NSRange(location: start, length: end - start)
                    if shouldChangeText(in: atomRange, replacementString: "") {
                        textStorage?.replaceCharacters(in: atomRange, with: "")
                        setSelectedRange(NSRange(location: start, length: 0))
                        didChangeText()
                    }
                    return
                }
            }
        }
        super.deleteBackward(sender)
    }

    override func deleteForward(_ sender: Any?) {
        let sel = selectedRange()
        let len = (string as NSString).length
        if sel.length == 0, sel.location < len, !hasMarkedText() {
            let loc = sel.location
            if let atom = activeDecor.first(where: { $0.isAtom && $0.from <= loc && loc < $0.to }) {
                let start = max(0, min(len, atom.from))
                let end = max(start, min(len, atom.to))
                if end > start {
                    let atomRange = NSRange(location: start, length: end - start)
                    if shouldChangeText(in: atomRange, replacementString: "") {
                        textStorage?.replaceCharacters(in: atomRange, with: "")
                        setSelectedRange(NSRange(location: start, length: 0))
                        didChangeText()
                    }
                    return
                }
            }
        }
        super.deleteForward(sender)
    }

    override func moveUp(_ sender: Any?) {
        if hasCaretAnchoredOverlay?() == true {
            onSendOverlayArrow?(true)
            return
        }
        super.moveUp(sender)
    }

    override func moveDown(_ sender: Any?) {
        if hasCaretAnchoredOverlay?() == true {
            onSendOverlayArrow?(false)
            return
        }
        super.moveDown(sender)
    }

    private func containsAttachmentGlyphs() -> Bool {
        let ns = string as NSString
        for idx in 0..<ns.length {
            if TspTextFormatter.inlineSymbolName(forUtf16: ns.character(at: idx)) != nil {
                return true
            }
        }
        return false
    }

    override func didChangeText() {
        super.didChangeText()
        isApplyingLocalEdit = false
        if !activeDecor.isEmpty || hasAppliedDecorAttributes || containsAttachmentGlyphs() {
            applyDefaultTypingAttributes()
        } else {

            let baseFont = TspPalette.unscaledBodyFont(size: 14)
            let para = TspPalette.bodyParagraphStyle(lineSpacing: 3)
            typingAttributes = [
                .font: baseFont,
                .foregroundColor: TspPalette.fg,
                .paragraphStyle: para,
            ]
        }
        onContentHeightChanged?()
    }

    private static func hasDroppableContent(in pasteboard: NSPasteboard) -> Bool {
        if TspSurfaceView.pasteText(from: pasteboard, fileURLsOnly: true) != nil {
            return true
        }
        if let types = pasteboard.types, types.contains(.string) {
            return TspSurfaceView.pasteText(from: pasteboard, fileURLsOnly: false) != nil
        }
        return false
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if Self.hasDroppableContent(in: sender.draggingPasteboard) {
            return .copy
        }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if Self.hasDroppableContent(in: sender.draggingPasteboard) {
            return .copy
        }
        return super.draggingUpdated(sender)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if Self.hasDroppableContent(in: sender.draggingPasteboard) {
            return true
        }
        return super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if let joined = TspSurfaceView.pasteText(from: sender.draggingPasteboard, fileURLsOnly: true) {
            onDidDrop?()
            DispatchQueue.main.async { [weak self] in
                self?.whenEditsAcknowledged { [weak self] in
                    self?.onPasteTextToTerminal?(joined)
                }
            }
            return true
        }
        if onPasteTextToTerminal != nil,
           let rawText = TspSurfaceView.pasteText(from: sender.draggingPasteboard, fileURLsOnly: false),
           !rawText.isEmpty {
            let normalized = rawText
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            onDidDrop?()
            DispatchQueue.main.async { [weak self] in
                self?.whenEditsAcknowledged { [weak self] in
                    self?.onPasteTextToTerminal?(normalized)
                }
            }
            return true
        }
        return super.performDragOperation(sender)
    }

    override func paste(_ sender: Any?) {
        let pb = NSPasteboard.general
        if let joined = TspSurfaceView.pasteText(from: pb, fileURLsOnly: true) {
            whenEditsAcknowledged { [weak self] in
                self?.onPasteTextToTerminal?(joined)
            }
            return
        }
        if let rawText = pb.string(forType: .string), !rawText.isEmpty {
            let normalized = rawText
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            let sel = selectedRange()
            if let pasteToTerminal = onPasteTextToTerminal {
                if sel.length > 0, shouldChangeText(in: sel, replacementString: "") {
                    textStorage?.replaceCharacters(in: sel, with: "")
                    setSelectedRange(NSRange(location: sel.location, length: 0))
                    didChangeText()
                }
                whenEditsAcknowledged {
                    pasteToTerminal(normalized)
                }
            } else {
                insertText(normalized, replacementRange: sel)
            }
            return
        }
        if let types = pb.types, types.contains(.png) || types.contains(.tiff) {
            whenEditsAcknowledged { [weak self] in
                self?.onForwardPasteAction?()
            }
            return
        }
        super.paste(sender)
    }

    override func setSelectedRange(
        _ charRange: NSRange,
        affinity: NSSelectionAffinity,
        stillSelecting stillSelectingFlag: Bool
    ) {
        if !isSyncingFromProgram && !isApplyingLocalEdit && !isApplyingDictationEdit && dictationAnchor != nil {
            let prev = selectedRange()
            if prev != charRange {
                invalidateDictationAnchorAndNotify()
            }
        }
        if charRange.length == 0 {
            selectionAnchor = nil
        } else if let existing = selectionAnchor,
                  existing != charRange.location && existing != NSMaxRange(charRange) {
            selectionAnchor = nil
        }
        super.setSelectedRange(charRange, affinity: affinity, stillSelecting: stillSelectingFlag)
        if !ghostText.isEmpty {
            needsDisplay = true
        }
        guard !isSyncingFromProgram,
              !isApplyingLocalEdit,
              !stillSelectingFlag,
              !hasMarkedText(),
              charRange.length == 0,
              charRange.location != lastEmittedCursor,
              let sf = activeSurfaceId,
              let id = activeNodeId else {
            return
        }
        let len = (string as NSString).length
        let clamped = max(0, min(len, charRange.location))
        lastEmittedCursor = clamped
        if hasUnackedEdits {
            hasUnsentLocalEdit = true
            return
        }
        onEdit?(sf, id, clamped, clamped, "", clamped, len)
    }

    private func activeAnchorAndHead() -> (anchor: Int, head: Int) {
        let cur = selectedRange()
        if cur.length == 0 {
            return (cur.location, cur.location)
        }
        let anchor: Int
        if let existing = selectionAnchor,
           existing == cur.location || existing == NSMaxRange(cur) {
            anchor = existing
        } else {
            anchor = (selectionAffinity == .upstream) ? NSMaxRange(cur) : cur.location
        }
        let head = (anchor == cur.location) ? NSMaxRange(cur) : cur.location
        return (anchor, head)
    }

    private func modifySelection(to target: Int) {
        let len = (string as NSString).length
        let clampedTarget = max(0, min(len, target))
        let (anchor, _) = activeAnchorAndHead()
        selectionAnchor = (clampedTarget == anchor) ? nil : anchor
        let start = min(anchor, clampedTarget)
        let end = max(anchor, clampedTarget)
        let affinity: NSSelectionAffinity = clampedTarget < anchor ? .upstream : .downstream
        setSelectedRange(NSRange(location: start, length: end - start), affinity: affinity, stillSelecting: false)
        scrollRangeToVisible(NSRange(location: clampedTarget, length: 0))
    }

    private func visualLineRange(for charIndex: Int) -> NSRange {
        let ns = string as NSString
        let len = ns.length
        guard len > 0 else { return NSRange(location: 0, length: 0) }
        let clamped = max(0, min(len, charIndex))
        // Caret at EOF right after a trailing newline sits on an empty final line.
        if clamped == len, ns.character(at: len - 1) == 0x0A {
            return NSRange(location: len, length: 0)
        }
        if let lm = layoutManager, let tc = textContainer, lm.numberOfGlyphs > 0 {
            lm.ensureLayout(for: tc)
            let probe = min(clamped, len - 1)
            let glyphIdx = lm.glyphIndexForCharacter(at: probe)
            var glyphLine = NSRange()
            lm.lineFragmentRect(forGlyphAt: glyphIdx, effectiveRange: &glyphLine)
            let charLine = lm.characterRange(forGlyphRange: glyphLine, actualGlyphRange: nil)
            var lineEnd = NSMaxRange(charLine)
            if lineEnd > charLine.location, ns.character(at: lineEnd - 1) == 0x0A {
                lineEnd -= 1
            }
            return NSRange(location: charLine.location, length: max(0, lineEnd - charLine.location))
        }
        var start = 0
        var contentsEnd = 0
        ns.getLineStart(&start, end: nil, contentsEnd: &contentsEnd, for: NSRange(location: min(clamped, len), length: 0))
        return NSRange(location: start, length: max(0, contentsEnd - start))
    }

    override func moveToBeginningOfLineAndModifySelection(_ sender: Any?) {
        let (_, head) = activeAnchorAndHead()
        modifySelection(to: visualLineRange(for: head).location)
    }

    override func moveToLeftEndOfLineAndModifySelection(_ sender: Any?) {
        moveToBeginningOfLineAndModifySelection(sender)
    }

    override func moveToEndOfLineAndModifySelection(_ sender: Any?) {
        let (_, head) = activeAnchorAndHead()
        modifySelection(to: NSMaxRange(visualLineRange(for: head)))
    }

    override func moveToRightEndOfLineAndModifySelection(_ sender: Any?) {
        moveToEndOfLineAndModifySelection(sender)
    }

    override func moveToBeginningOfParagraphAndModifySelection(_ sender: Any?) {
        let ns = string as NSString
        let (_, head) = activeAnchorAndHead()
        var start = 0
        ns.getParagraphStart(&start, end: nil, contentsEnd: nil, for: NSRange(location: min(head, ns.length), length: 0))
        modifySelection(to: start)
    }

    override func moveToEndOfParagraphAndModifySelection(_ sender: Any?) {
        let ns = string as NSString
        let (_, head) = activeAnchorAndHead()
        var contentsEnd = 0
        ns.getParagraphStart(nil, end: nil, contentsEnd: &contentsEnd, for: NSRange(location: min(head, ns.length), length: 0))
        modifySelection(to: contentsEnd)
    }

    override func moveToBeginningOfDocumentAndModifySelection(_ sender: Any?) {
        modifySelection(to: 0)
    }

    override func moveToEndOfDocumentAndModifySelection(_ sender: Any?) {
        modifySelection(to: (string as NSString).length)
    }
    @objc func undo(_ sender: Any?) {
        guard canNativeUndo, let sf = activeSurfaceId, let id = activeNodeId else { return }
        whenEditsAcknowledged { [weak self] in
            self?.onUndo?(sf, id)
        }
    }

    @IBAction func clearTerminal(_ sender: Any?) {
        onForwardTerminalAction?(.clearTerminal)
    }

    @IBAction func increaseFontSize(_ sender: Any?) {
        onForwardTerminalAction?(.increaseFontSize)
    }

    @IBAction func decreaseFontSize(_ sender: Any?) {
        onForwardTerminalAction?(.decreaseFontSize)
    }

    private func isOnFirstVisualLine() -> Bool {
        guard let lm = layoutManager, textContainer != nil else { return true }
        let len = (string as NSString).length
        if len == 0 { return true }
        let loc = min(selectedRange().location, len)
        let glyphIdx = lm.glyphIndexForCharacter(at: min(loc, len - 1))
        var lineRange = NSRange()
        lm.lineFragmentRect(forGlyphAt: glyphIdx, effectiveRange: &lineRange)
        return lineRange.location == 0
    }

    private func isOnLastVisualLine() -> Bool {
        guard let lm = layoutManager, textContainer != nil else { return true }
        let len = (string as NSString).length
        if len == 0 { return true }
        let loc = selectedRange().location
        if loc >= len { return true }
        let glyphIdx = lm.glyphIndexForCharacter(at: loc)
        var lineRange = NSRange()
        lm.lineFragmentRect(forGlyphAt: glyphIdx, effectiveRange: &lineRange)
        return NSMaxRange(lineRange) >= lm.numberOfGlyphs
    }

    /// Set while a key is handed to the terminal. Ghostty runs the event through
    /// `interpretKeyEvents`, and with real keyboard input the system input method answers this
    /// editor (the first responder's active input context), so Return would also insert a newline
    /// here and Tab a tab before omp sees the key.
    private var isForwardingKey = false

    private func forwardKey(_ event: NSEvent) {
        whenEditsAcknowledged { [weak self] in
            guard let self else { return }
            isForwardingKey = true
            defer { isForwardingKey = false }
            onForwardKey?(event)
        }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        guard !isForwardingKey else { return }
        super.insertText(string, replacementRange: replacementRange)
    }

    override func doCommand(by selector: Selector) {
        guard !isForwardingKey else { return }
        super.doCommand(by: selector)
    }

    static func matchingHoldKey(for event: NSEvent, in holdKeys: [String]) -> String? {
        guard !holdKeys.isEmpty else { return nil }
        let eventMods = event.modifierFlags.intersection([.shift, .control, .option, .command])
        let eventChar = event.charactersIgnoringModifiers?.lowercased()
        let code = event.keyCode
        for raw in holdKeys {
            let parts = raw.split(separator: "+", omittingEmptySubsequences: false).map {
                $0.trimmingCharacters(in: .whitespaces).lowercased()
            }
            guard let keyPart = parts.last, !keyPart.isEmpty else { continue }
            var reqMods: NSEvent.ModifierFlags = []
            var validMods = true
            for mod in parts.dropLast() {
                switch mod {
                case "shift": reqMods.insert(.shift)
                case "ctrl", "control": reqMods.insert(.control)
                case "alt", "opt", "option": reqMods.insert(.option)
                case "cmd", "command", "super", "meta": reqMods.insert(.command)
                default: validMods = false
                }
            }
            guard validMods, eventMods == reqMods else { continue }
            let keyMatches: Bool
            switch keyPart {
            case "space": keyMatches = (code == 0x31 || eventChar == " ")
            case "enter", "return": keyMatches = (code == 0x24 || code == 0x4C)
            case "tab": keyMatches = (code == 0x30)
            case "esc", "escape": keyMatches = (code == 0x35)
            case "backspace": keyMatches = (code == 0x33)
            case "delete", "del": keyMatches = (code == 0x75)
            case "up", "arrowup": keyMatches = (code == 0x7E)
            case "down", "arrowdown": keyMatches = (code == 0x7D)
            case "left", "arrowleft": keyMatches = (code == 0x7B)
            case "right", "arrowright": keyMatches = (code == 0x7C)
            case "home": keyMatches = (code == 0x73)
            case "end": keyMatches = (code == 0x77)
            case "pageup": keyMatches = (code == 0x74)
            case "pagedown": keyMatches = (code == 0x79)
            case "f1": keyMatches = (code == 0x7A)
            case "f2": keyMatches = (code == 0x78)
            case "f3": keyMatches = (code == 0x63)
            case "f4": keyMatches = (code == 0x76)
            case "f5": keyMatches = (code == 0x60)
            case "f6": keyMatches = (code == 0x61)
            case "f7": keyMatches = (code == 0x62)
            case "f8": keyMatches = (code == 0x64)
            case "f9": keyMatches = (code == 0x65)
            case "f10": keyMatches = (code == 0x6D)
            case "f11": keyMatches = (code == 0x67)
            case "f12": keyMatches = (code == 0x6F)
            case "f13": keyMatches = (code == 0x69)
            case "f14": keyMatches = (code == 0x6B)
            case "f15": keyMatches = (code == 0x71)
            case "f16": keyMatches = (code == 0x6A)
            case "f17": keyMatches = (code == 0x40)
            case "f18": keyMatches = (code == 0x4F)
            case "f19": keyMatches = (code == 0x50)
            case "f20": keyMatches = (code == 0x5A)
            default: keyMatches = (eventChar == keyPart)
            }
            if keyMatches {
                return raw
            }
        }
        return nil
    }

    override func keyUp(with event: NSEvent) {
        if let held = activeHold, event.keyCode == held.keyCode {
            releaseActiveHold()
        }
        super.keyUp(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        onExitTrayMode?()
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if onTrayKeyDown?(event) == true {
            return
        }
        let mods = event.modifierFlags.intersection([.shift, .control, .option, .command])
        if mods.isEmpty && (event.keyCode == 0x24 || event.keyCode == 0x4C) {
            let overlayOpen = (hasCaretAnchoredOverlay?() == true)
            if !overlayOpen {
                if let held = activeHold, held.isNativeSpace {
                    held.timer?.cancel()
                    activeHold = nil
                } else {
                    releaseActiveHold()
                }
                settleDictationAnchor(discardPartial: false)
                onSettleDictationBeforeSubmit?()
            }
            // Submit (or accept autocomplete) only once omp holds every typed character.
            whenEditsAcknowledged { [weak self] in
                guard let self else { return }
                if onAcceptAutocomplete?() == true {
                    return
                }
                if overlayOpen {
                    if let held = activeHold, held.isNativeSpace {
                        held.timer?.cancel()
                        activeHold = nil
                    } else {
                        releaseActiveHold()
                    }
                    settleDictationAnchor(discardPartial: false)
                    onSettleDictationBeforeSubmit?()
                }
                if allowBareExitCommand,
                   hasCaretAnchoredOverlay?() != true,
                   string.trimmingCharacters(in: .whitespacesAndNewlines) == "exit",
                   let sf = activeSurfaceId,
                   let id = activeNodeId {
                    let beforeLen = (string as NSString).length
                    onEdit?(sf, id, 0, beforeLen, "/exit", 5, beforeLen)
                }
                if hasCaretAnchoredOverlay?() != true,
                   !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    onSubmit?()
                }
                forwardKey(event)
            }
            return
        }

        var startedHoldPreLen: Int?
        var startedHoldPreSel: NSRange?
        if let held = activeHold {
            if event.keyCode == held.keyCode {
                // Swallow auto-repeats of a held key (both before and after the hold threshold).
                return
            }
            releaseActiveHold()
        } else if !event.isARepeat,
                  !hasMarkedText(),
                  nativeSpaceHoldEnabled,
                  event.charactersIgnoringModifiers == ",",
                  mods.isEmpty,
                  selectedRange().length == 0,
                  let sf = activeSurfaceId,
                  let id = activeNodeId {
            startedHoldPreLen = (string as NSString).length
            startedHoldPreSel = selectedRange()
            let work = DispatchWorkItem { [weak self] in
                guard let self, var current = self.activeHold, current.timer != nil else { return }
                current.timer = nil
                let rangeToDelete = current.insertedRange
                current.insertedRange = nil
                self.activeHold = current
                if let r = rangeToDelete,
                   self.selectedRange() == NSRange(location: NSMaxRange(r), length: 0),
                   NSMaxRange(r) <= (self.string as NSString).length,
                   self.shouldChangeText(in: r, replacementString: "") {
                    self.replaceCharacters(in: r, with: "")
                    self.didChangeText()
                }
                let holdSf = current.surfaceId
                let holdId = current.nodeId
                current.nativeHoldToken = self.onNativeSpaceHoldStart?(holdSf, holdId)
                if self.activeHold?.keyCode == current.keyCode, self.activeHold?.isNativeSpace == true {
                    self.activeHold = current
                }
            }
            activeHold = ActiveHold(
                keyCode: event.keyCode,
                surfaceId: sf,
                nodeId: id,
                keyName: ",",
                isNativeSpace: true,
                nativeHoldToken: nil,
                timer: work,
                insertedRange: nil
            )
            DispatchQueue.main.asyncAfter(deadline: .now() + holdDurationSeconds, execute: work)
        } else if !event.isARepeat,
                  !hasMarkedText(),
                  let sf = activeSurfaceId,
                  let id = activeNodeId,
                  let matchedName = Self.matchingHoldKey(for: event, in: holdKeys) {
            startedHoldPreLen = (string as NSString).length
            startedHoldPreSel = selectedRange()
            let work = DispatchWorkItem { [weak self] in
                guard let self, var current = self.activeHold, current.timer != nil else { return }
                current.timer = nil
                let rangeToDelete = current.insertedRange
                current.insertedRange = nil
                self.activeHold = current
                if let r = rangeToDelete,
                   self.selectedRange() == NSRange(location: NSMaxRange(r), length: 0),
                   NSMaxRange(r) <= (self.string as NSString).length,
                   self.shouldChangeText(in: r, replacementString: "") {
                    self.replaceCharacters(in: r, with: "")
                    self.didChangeText()
                }
                let holdSf = current.surfaceId
                let holdId = current.nodeId
                let holdKey = current.keyName
                self.whenEditsAcknowledged { [weak self] in
                    self?.onHold?(holdSf, holdId, holdKey, true)
                }
            }
            activeHold = ActiveHold(
                keyCode: event.keyCode,
                surfaceId: sf,
                nodeId: id,
                keyName: matchedName,
                isNativeSpace: false,
                nativeHoldToken: nil,
                timer: work,
                insertedRange: nil
            )
            DispatchQueue.main.asyncAfter(deadline: .now() + holdDurationSeconds, execute: work)
        }
        // Home (0x73) / End (0x77) with Shift or Cmd+Shift: anchored line/document selection.
        if event.keyCode == 0x73 || event.keyCode == 0x77 {
            let toStart = (event.keyCode == 0x73)
            if mods == [.command, .shift] {
                if toStart {
                    moveToBeginningOfDocumentAndModifySelection(nil)
                } else {
                    moveToEndOfDocumentAndModifySelection(nil)
                }
                return
            }
            if mods == .shift {
                if toStart {
                    moveToBeginningOfLineAndModifySelection(nil)
                } else {
                    moveToEndOfLineAndModifySelection(nil)
                }
                return
            }
            if mods == .command {
                if toStart {
                    moveToBeginningOfDocument(nil)
                } else {
                    moveToEndOfDocument(nil)
                }
                return
            }
        }
        if mods.contains(.command) {
            super.keyDown(with: event)
            return
        }
        if mods.isEmpty && (event.keyCode == 0x74 || event.keyCode == 0x79) {
            onPageScroll?(event.keyCode == 0x74)
            return
        }
        if mods == .shift && (event.keyCode == 0x24 || event.keyCode == 0x4C) {
            insertNewlineIgnoringFieldEditor(nil)
            return
        }
        if event.keyCode == 0x30 || event.keyCode == 0x35 {
            whenEditsAcknowledged { [weak self] in
                guard let self else { return }
                if mods.isEmpty && event.keyCode == 0x30 && onAcceptAutocomplete?() == true {
                    return
                }
                forwardKey(event)
            }
            return
        }
        if mods.isEmpty && event.keyCode == 0x7C && !ghostText.isEmpty && isCaretAtEndOfLine {
            forwardKey(event)
            return
        }
        if mods == .option, event.charactersIgnoringModifiers?.lowercased() == "p" {
            // Alt+P opens omp's session model picker. Ghostty encodes Option+P as `π` unless
            // option-as-alt is set, so send the meta sequence (ESC p) straight to the PTY.
            whenEditsAcknowledged { [weak self] in
                self?.onDismissOverlays?()
                self?.onSendRawPty?(Data([0x1B, 0x70]))
            }
            return
        }
        if mods == .option,
           event.charactersIgnoringModifiers?.lowercased() == "a",
           isLiveOmpInput?() == true {
            // Alt+A focuses omp's Agents Tray / Agent Hub. Bypass Option-key `å` composition
            // and send the meta sequence (ESC a) straight to the PTY (scoped to live omp input).
            whenEditsAcknowledged { [weak self] in
                self?.onSendRawPty?(Data([0x1B, 0x61]))
            }
            return
        }
        if mods == .control, let ch = event.charactersIgnoringModifiers?.lowercased() {
            let overlayOpen = hasCaretAnchoredOverlay?() == true
            if overlayOpen && (ch == "n" || ch == "p") {
                onSendOverlayArrow?(ch == "p")
                return
            }
            if ch == "c" || ch == "o" || ch == "l" || ch == "r" || ch == "."
                || (ch == "s" && isLiveOmpInput?() == true)
                || (ch == "d" && string.isEmpty)
                || (ch == "f" && !ghostText.isEmpty && isCaretAtEndOfLine) {
                forwardKey(event)
                return
            }

        }
        if mods.isEmpty && (event.keyCode == 0x7E || event.keyCode == 0x7D) {
            let isUp = (event.keyCode == 0x7E)
            if hasCaretAnchoredOverlay?() == true {
                onSendOverlayArrow?(isUp)
                return
            }
            let atEdge = isUp ? isOnFirstVisualLine() : isOnLastVisualLine()
            if atEdge {
                forwardKey(event)
                return
            }
        }
        super.keyDown(with: event)
        if let preLen = startedHoldPreLen,
           let preSel = startedHoldPreSel,
           var held = activeHold,
           held.keyCode == event.keyCode,
           held.timer != nil {
            let postLen = (string as NSString).length
            let delta = postLen - preLen
            let postSel = selectedRange()
            if delta > 0, preSel.length == 0, postSel.length == 0,
               postSel.location == preSel.location + delta {
                held.insertedRange = NSRange(location: preSel.location, length: delta)
                activeHold = held
            }
        }
    }
}

/// Parses `omp`'s OSC 0 title (`"<sessionName> · #1245"`) and resolves GitHub/GitLab/Bitbucket PR URLs
/// from the local `.git/config` without spawning subprocesses.
enum TspGitPrHelper {
    /// Splits a raw session title into clean session name + optional PR number when it ends with `· #<digits>`.
    static func parseSessionAndPr(from raw: String) -> (sessionName: String, prNumber: Int?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", nil) }
        if let range = trimmed.range(of: #"(?:^|\s)·\s*#([1-9][0-9]*)$"#, options: .regularExpression) {
            let suffix = trimmed[range]
            if let hashIdx = suffix.lastIndex(of: "#"),
               let num = Int(suffix[suffix.index(after: hashIdx)...]) {
                var name = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if name == "π" || name == "omp" { name = "" }
                return (name, num)
            }
        }
        if let range = trimmed.range(of: #"^#([1-9][0-9]*)$"#, options: .regularExpression),
           let num = Int(trimmed[trimmed.index(after: range.lowerBound)...]) {
            return ("", num)
        }
        return (trimmed, nil)
    }

    /// Reads the git remote URL (`origin` preferred, else first remote) for `workingDirectory`
    /// (supporting normal repos and linked worktrees where `.git` is a `gitdir:` file).
    static func gitRemoteURL(for workingDirectory: String) -> String? {
        guard !workingDirectory.isEmpty else { return nil }
        let fm = FileManager.default
        var dir = URL(fileURLWithPath: workingDirectory, isDirectory: true).standardizedFileURL
        while true {
            let dotGit = dir.appendingPathComponent(".git")
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dotGit.path, isDirectory: &isDir) {
                let configURL: URL?
                if isDir.boolValue {
                    configURL = dotGit.appendingPathComponent("config")
                } else if let text = try? String(contentsOf: dotGit, encoding: .utf8),
                          let line = text.split(whereSeparator: \.isNewline)
                              .first(where: { $0.lowercased().hasPrefix("gitdir:") }) {
                    let rawPath = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                    let gitDir = rawPath.hasPrefix("/")
                        ? URL(fileURLWithPath: rawPath, isDirectory: true)
                        : dir.appendingPathComponent(rawPath, isDirectory: true).standardizedFileURL
                    let commonDirFile = gitDir.appendingPathComponent("commondir")
                    if let commonRaw = try? String(contentsOf: commonDirFile, encoding: .utf8)
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                       !commonRaw.isEmpty {
                        let commonDir = commonRaw.hasPrefix("/")
                            ? URL(fileURLWithPath: commonRaw, isDirectory: true)
                            : gitDir.appendingPathComponent(commonRaw, isDirectory: true).standardizedFileURL
                        configURL = commonDir.appendingPathComponent("config")
                    } else {
                        configURL = gitDir.appendingPathComponent("config")
                    }
                } else {
                    configURL = nil
                }
                if let configURL, let configText = try? String(contentsOf: configURL, encoding: .utf8) {
                    return parseRemoteURL(fromGitConfig: configText)
                }
                return nil
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { return nil }
            dir = parent
        }
    }

    /// Extracts `remote.origin.url` (or the first `[remote "..."]` url) from a `.git/config` file.
    static func parseRemoteURL(fromGitConfig content: String) -> String? {
        var currentRemote: String?
        var firstRemoteURL: String?
        for rawLine in content.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                let header = line.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
                if header.lowercased().hasPrefix("remote "),
                   let q1 = header.firstIndex(of: "\""),
                   let q2 = header.lastIndex(of: "\""), q2 > q1 {
                    currentRemote = String(header[header.index(after: q1)..<q2])
                } else {
                    currentRemote = nil
                }
                continue
            }
            guard let remote = currentRemote else { continue }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            guard key == "url" else { continue }
            let val = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            guard !val.isEmpty else { continue }
            if remote == "origin" { return val }
            if firstRemoteURL == nil { firstRemoteURL = val }
        }
        return firstRemoteURL
    }

    /// Builds a clickable HTTPS PR/MR URL from a git remote URL and PR number.
    static func pullRequestURL(prNumber: Int, remoteURL: String) -> URL? {
        let trimmed = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard prNumber > 0, !trimmed.isEmpty else { return nil }
        let host: String
        var repoPath: String

        if trimmed.contains("://") {
            guard let comps = URLComponents(string: trimmed),
                  let h = comps.host, !h.isEmpty else { return nil }
            host = h
            repoPath = comps.path
        } else if let colon = trimmed.firstIndex(of: ":") {
            let hostPart = String(trimmed[..<colon])
            host = hostPart.split(separator: "@").last.map(String.init) ?? hostPart
            repoPath = String(trimmed[trimmed.index(after: colon)...])
        } else {
            return nil
        }

        while repoPath.hasPrefix("/") { repoPath.removeFirst() }
        while repoPath.hasSuffix("/") { repoPath.removeLast() }
        if repoPath.hasSuffix(".git") { repoPath.removeLast(4) }
        guard !host.isEmpty, !repoPath.isEmpty else { return nil }

        let lowerHost = host.lowercased()
        let prPath: String
        if lowerHost.contains("gitlab") {
            prPath = "/\(repoPath)/-/merge_requests/\(prNumber)"
        } else if lowerHost.contains("bitbucket") {
            prPath = "/\(repoPath)/pull-requests/\(prNumber)"
        } else {
            prPath = "/\(repoPath)/pull/\(prNumber)"
        }
        return URL(string: "https://\(host)\(prPath)")
    }

    static func resolvePullRequestURL(prNumber: Int, workingDirectory: String) -> URL? {
        guard let remote = gitRemoteURL(for: workingDirectory) else { return nil }
        return pullRequestURL(prNumber: prNumber, remoteURL: remote)
    }
}

/// Responsive composer footer bar: separates logical fields with centered dots (`·`), keeps
/// model + effort and branch + git-status tightly paired, narrows spacing (`5pt` → `4pt`, keeping
/// `NSTextField` frames non-overlapping while saving space vs `16pt` empty gaps) when horizontal
/// space gets tight, and hides context summary before dir/branch get crushed.
final class TspComposerBarRow: NSStackView {
    var normalSpacing: CGFloat = 5
    var tightSpacing: CGFloat = 4
    var modelEffortSpacing: CGFloat = 5
    var branchStatusSpacing: CGFloat = 6
    weak var modelView: NSView?
    weak var effortView: NSView?
    weak var branchChipView: NSView?
    weak var branchStatusView: NSView?
    weak var contextView: NSView?
    weak var flexSpacer: NSView?
    var separatorViews: Set<ObjectIdentifier> = []
    var shrinkableViews: [NSView] = []
    private var cachedNaturalWidths: [ObjectIdentifier: CGFloat] = [:]

    func invalidateNaturalWidth(of view: NSView) {
        cachedNaturalWidths.removeValue(forKey: ObjectIdentifier(view))
        needsLayout = true
    }

    private func isSeparator(_ view: NSView) -> Bool {
        separatorViews.contains(ObjectIdentifier(view))
    }

    private func isContentVisible(_ view: NSView, includeContext: Bool) -> Bool {
        if view === flexSpacer || isSeparator(view) { return false }
        if view === contextView { return includeContext }
        return !view.isHidden
    }

    private func visibleItems(includeContext: Bool) -> [NSView] {
        let views = arrangedSubviews
        let spacerIdx = views.firstIndex { $0 === flexSpacer }
        func sideItems(_ slice: ArraySlice<NSView>) -> [NSView] {
            var out: [NSView] = []
            var seenVisibleContent = false
            var pendingSeparator: NSView?
            for v in slice {
                if isSeparator(v) {
                    if seenVisibleContent { pendingSeparator = v }
                } else if isContentVisible(v, includeContext: includeContext) {
                    if let sep = pendingSeparator {
                        out.append(sep)
                        pendingSeparator = nil
                    }
                    out.append(v)
                    seenVisibleContent = true
                }
            }
            return out
        }
        if let spacerIdx {
            return sideItems(views[..<spacerIdx]) + sideItems(views[views.index(after: spacerIdx)...])
        }
        return sideItems(views[...])
    }

    func syncSeparatorVisibility() {
        let views = arrangedSubviews
        let spacerIdx = views.firstIndex { $0 === flexSpacer }
        let includeContext = contextView.map { !$0.isHidden } ?? true
        func syncSide(_ slice: ArraySlice<NSView>) {
            var seenVisibleContent = false
            var pendingSeparator: NSView?
            for v in slice {
                if isSeparator(v) {
                    if let prev = pendingSeparator, !prev.isHidden {
                        prev.isHidden = true
                    }
                    if seenVisibleContent {
                        pendingSeparator = v
                    } else if !v.isHidden {
                        v.isHidden = true
                    }
                } else if isContentVisible(v, includeContext: includeContext) {
                    if let sep = pendingSeparator {
                        if sep.isHidden { sep.isHidden = false }
                        pendingSeparator = nil
                    }
                    seenVisibleContent = true
                }
            }
            if let trailing = pendingSeparator, !trailing.isHidden {
                trailing.isHidden = true
            }
        }
        if let spacerIdx {
            syncSide(views[..<spacerIdx])
            syncSide(views[views.index(after: spacerIdx)...])
        } else {
            syncSide(views[...])
        }
    }

    private func naturalWidth(of view: NSView) -> CGFloat {
        let id = ObjectIdentifier(view)
        if let cached = cachedNaturalWidths[id], cached > 0 {
            return cached
        }
        let intrinsic = view.intrinsicContentSize.width
        let w = intrinsic > 0 ? intrinsic : view.fittingSize.width
        if w > 0 { cachedNaturalWidths[id] = w }
        return max(0, w)
    }

    private func totalWidth(spacing sp: CGFloat, includeContext: Bool, useShrinkFloor: Bool) -> CGFloat {
        let shrinkSet = Set(shrinkableViews.map(ObjectIdentifier.init))
        let items = visibleItems(includeContext: includeContext)
        guard !items.isEmpty else { return 0 }
        var sum: CGFloat = edgeInsets.left + edgeInsets.right
        for (idx, v) in items.enumerated() {
            if useShrinkFloor && shrinkSet.contains(ObjectIdentifier(v)) {
                sum += min(naturalWidth(of: v), 72)
            } else {
                sum += naturalWidth(of: v)
            }
            if idx + 1 < items.count {
                if v === modelView && items[idx + 1] === effortView {
                    sum += modelEffortSpacing
                } else if v === branchChipView && items[idx + 1] === branchStatusView {
                    sum += branchStatusSpacing
                } else {
                    sum += sp
                }
            }
        }
        // Account for flexSpacer's extra gap only when visible items sit on both sides of it.
        if let flexSpacer, let spacerIdx = arrangedSubviews.firstIndex(where: { $0 === flexSpacer }) {
            let hasLeading = arrangedSubviews[..<spacerIdx].contains { isContentVisible($0, includeContext: includeContext) }
            let hasTrailing = arrangedSubviews[arrangedSubviews.index(after: spacerIdx)...].contains { isContentVisible($0, includeContext: includeContext) }
            if hasLeading && hasTrailing {
                sum += sp
            }
        }
        return sum
    }

    override func layout() {
        let avail = bounds.width
        if avail > 1 {
            let naturalAtNormal = totalWidth(spacing: normalSpacing, includeContext: true, useShrinkFloor: false)
            let isTight = naturalAtNormal > avail
            let desiredSpacing = isTight ? tightSpacing : normalSpacing
            if abs(spacing - desiredSpacing) > 0.5 {
                spacing = desiredSpacing
            }
            if let modelView, effortView != nil {
                setCustomSpacing(modelEffortSpacing, after: modelView)
            }
            if let branchChipView, branchStatusView != nil {
                setCustomSpacing(branchStatusSpacing, after: branchChipView)
            }
            if let contextView {
                let minNeededWithContext = totalWidth(spacing: desiredSpacing, includeContext: true, useShrinkFloor: true)
                let shouldHideContext = minNeededWithContext > avail
                if contextView.isHidden != shouldHideContext {
                    contextView.isHidden = shouldHideContext
                    invalidateIntrinsicContentSize()
                    needsUpdateConstraints = true
                }
            }
        }
        syncSeparatorVisibility()
        super.layout()
    }
}
