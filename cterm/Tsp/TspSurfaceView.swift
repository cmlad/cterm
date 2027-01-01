import AppKit

// MARK: - Main Pure-AppKit TSP Surface View

final class TspSurfaceView: NSView {
    /// The scroll view can consume a wheel event even when its clip is already at the top.
    private final class MainScrollView: NSScrollView {
        var onScrollUp: (() -> Void)?
        var onTile: (() -> Void)?

        override func scrollWheel(with event: NSEvent) {
            super.scrollWheel(with: event)
            if event.scrollingDeltaY > 0 { onScrollUp?() }
        }

        override func tile() {
            super.tile()
            onTile?()
        }
    }

    static let contentMaxWidth: CGFloat = 1200
    static let narrowComposerThreshold: CGFloat = 700
    var lastComposerNarrow = false
    var mainIsFullScreenPicker = false
    enum LayerOverlayLayout {
        case caret(
            lead: NSLayoutConstraint,
            prefWidth: NSLayoutConstraint,
            minWidth: NSLayoutConstraint,
            maxWidth: NSLayoutConstraint,
            maxHeight: NSLayoutConstraint
        )
        case screenPicker(width: NSLayoutConstraint, height: NSLayoutConstraint)
        case modalPicker(width: NSLayoutConstraint, height: NSLayoutConstraint, picker: TspPickerView?)
        case centeredModal(
            maxWidth: NSLayoutConstraint,
            minWidth: NSLayoutConstraint,
            maxHeight: NSLayoutConstraint,
            isLarge: Bool
        )
        case fullModal(width: NSLayoutConstraint, height: NSLayoutConstraint)
    }

    var mainStackLeadingConstraint: NSLayoutConstraint?
    var mainStackWidthConstraint: NSLayoutConstraint?
    var dockStackWidthConstraint: NSLayoutConstraint?
    var layerOverlayLayouts: [LayerOverlayLayout] = []
    let session: TspSession
    let mainScrollView: NSScrollView
    let mainContentView = TspMainDocumentView()
    let mainStack = NSStackView()
    let dockSeparator = NSView()
    let dockContainer = FlippedView()
    let layerHost = TspLayerHostView()
    /// Inline transcripts stick to their bottom while this is set. It follows the viewport's position
    /// whenever the clip origin moves (user or programmatic scroll), never content growth, so
    /// scrolling up a few points releases the pin instead of being snapped back by the next render.
    var mainFollowsBottom = true
    var lastObservedMainClipOriginY: CGFloat = 0

    /// Incremental cache of top-level `main` child views keyed by node ID (§5.1); `slot` is the
    /// `mainStack` arranged view holding `view`.
    var mainItemCache: [String: (view: NSView, slot: TspMainItemSlot, subtreeVersion: UInt64, foldVersion: UInt64, blobVersion: UInt64, hasBlobRef: Bool, hasLiveClock: Bool)] = [:]
    private var mainItemOrder: [String] = []
    /// Clip origin of the last `updateMainItemMounting` pass; scrolling re-evaluates once it moves a
    /// half viewport from here (or when the clip grows taller).
    var lastMountPassClipY: CGFloat?
    var lastMountPassClipHeight: CGFloat?
    var isUpdatingMainItemMounting = false
    var isRenderingMainLayout = false
    var mainMountCheckScheduled = false
    var lastLayoutBoundsSize: NSSize = .zero
    /// Between `willStartLiveScroll` and `didEndLiveScroll` of `mainScrollView` (trackpad gesture
    /// including momentum).
    var isMainLiveScrolling = false
    /// Eventless folds, the todo popover and the floating toast (`TspSurfaceView+Agent`).
    let agentUi = TspAgentUiState()
    var blobImageCache: [String: NSImage] = [:]
    private struct RenderedSurfaceIdentity {
        let id: String
        let incarnation: UInt64
        let role: String?
        let drawsInline: Bool
    }
    private weak var lastRenderedSurface: TspSurface?
    private var lastRenderedSurfaceIdentity: RenderedSurfaceIdentity?
    var lastMainSubtreeVersion: UInt64 = 0
    var lastMainBlobVersion: UInt64 = 0
    var lastMainDrawsInline: Bool = false
    var cachedMainIsFullScreenPicker: Bool = false
    var cachedMainHasLiveClockNodes: Bool = false
    var mainVisibilityCache: [String: (subtreeVersion: UInt64, visible: Bool)] = [:]
    var cachedMainToastIds: [String] = []
    var lastDockSubtreeVersion: UInt64 = 0
    var lastDockBlobVersion: UInt64 = 0
    var lastRenderedFoldVersion: UInt64 = 0
    var lastLayerSubtreeVersion: UInt64 = 0
    var lastFocusedId: String?
    var lastPreeditText: String = ""
    /// The docked ask's scroll region (`TspSurfaceView+Ask`): its offset survives dock rebuilds, and
    /// the highlighted option is brought into view only when the highlight moves.
    weak var askScrollView: NSScrollView?
    var askScrollNodeId: String?
    var askScrollOffsetY: CGFloat = 0
    weak var askHighlightView: NSView?
    var askHighlightId: String?
    var askLastRevealedHighlightId: String?
    var lastActiveAskNodeId: String?
    var lastAutoFocusedAskNodeId: String?
    var lastRenderedComposerCwd: String?
    var lastRenderedComposerSessionName: String?
    var renderScheduled = false
    var pendingRenderWorkItem: DispatchWorkItem?
    var isViewOccluded = false
    var isApplyingLazyHeader = false
    var needsRenderWhenVisible = false
    var pointerTrackingArea: NSTrackingArea?
    var dynamicToolTipTag: NSView.ToolTipTag?
    weak var hoveredCopyButton: TspCodeCopyButton?
    /// The wide table whose scroller shows while hovered.
    weak var hoveredScrollTable: TspHorizontalScrollView?
    /// The label whose hovered link is underlined.
    weak var hoveredLinkLabel: TspSelectableLabel?
    /// The pointer shows a cursor set here (hand, or I-beam over a static text field) that no cursor
    /// rect restores on its own.
    var pointerCursorOverridden = false

    var lastMainRenderUptime: TimeInterval = 0
    var lastUserTypingUptime: TimeInterval = 0
    var clockTimer: Timer?
    var hasLiveClockNodes = false
    var mainHasLiveClockNodes = false
    var dockHasLiveClockNodes = false
    var isBuildingDock = false
    var currentMainRootChildId: String?
    var dockLiveClockUpdaters: [(Int, Double) -> Void] = []
    var dockTextUpdaters: [String: (TspNode) -> Void] = [:]
    var mainLiveClockUpdaters: [String: [(Int, Double) -> Void]] = [:]
    var lastMountedDockEditorId: String?
    var lastDockStructuralSignature: String = ""
    var clockPhase: Int = 0
    var caretVisible: Bool = true
    weak var focusedEditorView: NSView?
    var focusedCaretUpdater: ((Bool) -> Void)?
    var selectionObserver: NSObjectProtocol?
    var windowResignObserver: NSObjectProtocol?
    var selectionKeyMonitor: Any?
    var editorOutsideClickMonitor: Any?
    var pendingEditorOutsideClick: (surfaceId: String, nodeId: String, rawAction: String, downPoint: NSPoint)?
    var lastCopiedSelection: String = ""
    var copiedIconNodeIds: Set<String> = []
    var selectionFlashWorkItem: DispatchWorkItem?

    // MARK: - Cross-Block Transcript Selection State
    private struct TranscriptDragState {
        let downPointInWindow: NSPoint
        let anchorPointInDoc: NSPoint
        weak var initialLabel: TspSelectableLabel?
        var hasDragged: Bool = false
        var lastWindowPoint: NSPoint
    }
    private var transcriptDragState: TranscriptDragState?
    private var transcriptSelectionEntries: [(label: TspSelectableLabel, range: NSRange)] = []
    private var transcriptAutoScrollTimer: Timer?
    private var transcriptFlashWorkItem: DispatchWorkItem?
    var isDraggingTranscriptSelection: Bool { transcriptDragState != nil }
    var hasTranscriptSelection: Bool { !transcriptSelectionEntries.isEmpty }
    private var mainDocumentView: NSView { mainScrollView.documentView ?? mainStack }
    var activeOptionMenu: TspOptionMenuPopover?
    var optionMenuBackdrop: TspInteractiveBox?
    var optionMenuKeyMonitor: Any?
    var activeOptionMenuAnchorNodeId: String?
    var fullScreenPickerHeightConstraint: NSLayoutConstraint?
    /// The open click-to-enlarge image lightbox, if any, and its Escape monitor.
    var imageViewer: TspImageViewerView?
    var imageViewerKeyMonitor: Any?
    var dockEmptyHeightConstraint: NSLayoutConstraint?
    /// The dock's height cap: 48% of the pane, 60% while omp's ask holds the composer's place.
    var dockMaxHeightConstraint: NSLayoutConstraint?
    var dockAskMaxHeightConstraint: NSLayoutConstraint?
    var pickerViewCache: [String: TspPickerView] = [:]
    var tapeViewCache: [String: TspTapeView] = [:]
    var cachedGitRemoteByCwd: [String: String] = [:]
    var listViewCache: [String: TspListView] = [:]
    struct TspDocCommentDraft: Equatable {
        let commentId: String?
        let quote: String
        let at: Int
        let note: String
    }

    var docEditingNodeIds: Set<String> = []
    var docDraftTextByNodeId: [String: String] = [:]
    var docCommentingByNodeId: [String: TspDocCommentDraft] = [:]
    var docLastJumpNByNodeId: [String: Int] = [:]
    var docLiveDraftSyncByNodeId: [String: () -> Void] = [:]
    var treeOpenOverrides: [String: Bool] = [:]
    var treeLastPropOpen: [String: Bool] = [:]
    var activeOptionMenuDismissCallback: (() -> Void)?

    func resetDocAndTreeState() {
        docEditingNodeIds.removeAll()
        docDraftTextByNodeId.removeAll()
        docCommentingByNodeId.removeAll()
        docLastJumpNByNodeId.removeAll()
        docLiveDraftSyncByNodeId.removeAll()
        treeOpenOverrides.removeAll()
        treeLastPropOpen.removeAll()
    }

    func invalidateLocalTspUiState() {
        for sync in docLiveDraftSyncByNodeId.values { sync() }
        session.bumpLocalUiVersion()
        lastDockSubtreeVersion = 0
        scheduleRender()
    }
    static let nativeEditorMinLines = 3
    static let nativeEditorMaxLines = 5
    static let nativeEditorVerticalInset: CGFloat = 7
    static let nativeEditorLineSpacing: CGFloat = 3

    let nativeEditorBox = FlippedView()
    let nativeEditorScroll = NSScrollView()
    let nativeEditorView: TspEditorTextView = {
        let editor = TspEditorTextView(usingTextLayoutManager: false)
        let minH = TspSurfaceView.editorBoxHeight(forLineCount: TspSurfaceView.nativeEditorMinLines, layoutManager: editor.layoutManager)
        editor.frame = NSRect(x: 0, y: 0, width: 400, height: minH)
        return editor
    }()

    static func editorBoxHeight(forLineCount lines: Int, layoutManager: NSLayoutManager? = nil) -> CGFloat {
        let n = max(1, lines)
        let font = TspPalette.unscaledBodyFont(size: 14)
        let lineHeight: CGFloat
        if let lm = layoutManager {
            lineHeight = lm.defaultLineHeight(for: font)
        } else {
            lineHeight = ceil(font.ascender - font.descender + font.leading)
        }
        return ceil(CGFloat(n) * lineHeight + CGFloat(n - 1) * nativeEditorLineSpacing + nativeEditorVerticalInset * 2)
    }

    var nativeEditorMinHeight: CGFloat {
        Self.editorBoxHeight(forLineCount: Self.nativeEditorMinLines, layoutManager: nativeEditorView.layoutManager)
    }

    var nativeEditorMaxHeight: CGFloat {
        Self.editorBoxHeight(forLineCount: Self.nativeEditorMaxLines, layoutManager: nativeEditorView.layoutManager)
    }

    var nativeEditorActionButtonHeight: CGFloat {
        floor((nativeEditorMinHeight - 4) / 2)
    }

    let nativeEditorPlaceholder = NSTextField(labelWithString: "")
    var nativeEditorHeightConstraint: NSLayoutConstraint?
    var isUsingNativeEditor = false
    private var isFocusingNativeEditor = false
    var preeditText: String = "" {
        didSet {
            if preeditText != oldValue {
                scheduleRender()
            }
        }
    }

    /// Returns whether this pane is the currently active pane in its tab.
    var isActivePaneProvider: (() -> Bool)?
    /// Callback to keep `GhosttySurfaceView` as first responder when the user clicks inside TSP UI.
    var onRequestTerminalFirstResponder: (() -> Void)?
    /// Notifies `GhosttySurfaceView` when the native editor gains focus so terminal focus stays active.
    var onEditorDidFocus: (() -> Void)?
    /// Current cell geometry provider for `resize` + `ack`.
    var geometryProvider: (() -> (cols: Int, cellW: Double, cellH: Double))?
    /// Forward keys (Enter, Tab, Esc, Ctrl+C, Opt+P, history arrows) from the native editor to Ghostty PTY.
    var onForwardKeyToTerminal: ((NSEvent) -> Void)?
    /// Forward terminal-scoped menu actions (Cmd+K, Cmd+Shift+=/-) when the native editor is first responder.
    var onForwardTerminalAction: ((TspTerminalMenuAction) -> Void)?
    /// Forward dropped file paths or pasted terminal payloads to Ghostty bracketed paste so `omp` attaches images/files.
    var onPasteTextToTerminal: ((String) -> Void)?
    /// Forward raw clipboard image paste (`paste_from_clipboard`) to Ghostty when pasting screenshots without text/fileURL.
    var onForwardPasteAction: (() -> Void)?
    /// Current formatted working directory (e.g. `~/src/cterm`) displayed before git branch in composer bar.
    var workingDirectoryProvider: (() -> String)?
    /// Current session title derived from terminal OSC 0/2 title or surface title.
    var sessionNameProvider: (() -> String)?

    // MARK: - Native Dictation (state & callbacks wired by TerminalWindowController)
    var nativeDictationEnabled: Bool = false {
        didSet {
            if nativeDictationEnabled != oldValue {
                lastDockSubtreeVersion = 0
                lastDockStructuralSignature = ""
                lastDockNativeDictationEditorId = nil
            }
        }
    }
    private(set) var nativeDictationState: TspDictationUiState = .idle
    var onToggleNativeDictation: ((_ surfaceId: String, _ surfaceIncarnation: UInt64, _ editorNodeId: String) -> Void)?
    var onStopNativeDictation: (() -> Void)?
    var onCancelNativeDictation: (() -> Void)?
    var onNativeSpaceHoldStart: ((_ surfaceId: String, _ surfaceIncarnation: UInt64, _ editorNodeId: String) -> UInt64?)?
    var onNativeSpaceHoldEnd: ((_ token: UInt64) -> Void)?
    var onSettleDictationBeforeSubmit: (() -> Void)?
    var onDictationAnchorInvalidated: ((_ sessionID: UInt64) -> Void)?
    var onNativeDictationTargetLost: (() -> Void)?

    weak var nativeDictationMicBox: TspInteractiveBox?
    weak var nativeDictationMicIcon: NSImageView?
    weak var nativeDictationBarRow: TspComposerBarRow?
    weak var nativeDictationFooterSlot: NSView?
    weak var nativeDictationWaveView: TspDictationWaveView?
    weak var nativeDictationClockLabel: NSTextField?
    var nativeDictationSans: Bool = false
    private var nativeDictationClockTimer: Timer?
    private var lastDockNativeDictationEditorId: String?
    private enum MicButtonStyleKey: Equatable {
        case idle, recording, busy, error(String)
    }
    private var lastNativeDictationMicStyle: MicButtonStyleKey?
    private var lastNativeDictationDownloadPercent: Int?
    /// Raw unformatted working directory path (e.g. `/Users/chris/src/cterm`) used to resolve git remote for PR links.
    var rawWorkingDirectoryProvider: (() -> String)?
    /// Git remote URL reported by the shell (`git_remote` user var); preferred over reading the
    /// local `.git/config`, which cannot see a remote host's checkout.
    var gitRemoteURLProvider: (() -> String?)?
    /// Optional URL open hook (defaults to `NSWorkspace.shared.open`).
    var onOpenURL: ((URL) -> Void)?
    /// Notifies the owning `GhosttySurfaceView` when the opaque TSP overlay shows/hides.
    var onVisibilityChanged: ((Bool) -> Void)?
    /// Find over `main` while the pane's search bar is open (`TspSurfaceFind.swift`).
    let findState = TspFindState()
    /// Reports `(total, zero-based selection)` find results; nil total clears the count.
    var onFindResultsChanged: ((Int?, Int?) -> Void)?
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    init(session: TspSession) {
        self.session = session
        let mainScrollView = MainScrollView()
        self.mainScrollView = mainScrollView
        super.init(frame: .zero)
        mainScrollView.onScrollUp = { [weak self] in self?.maybeRequestOlderHistory() }
        mainScrollView.onTile = { [weak self] in self?.updateContentWidths() }
        wantsLayer = true
        layer?.backgroundColor = TspPalette.canvasBg.cgColor
        // Sit above the Ghostty Metal view (zPosition 0) but below PaneTree.DimmingView
        // (zPosition 1) and chrome overlays (zPosition 2) so inactive panes dim the omp UI too.
        layer?.zPosition = 0.5
        isHidden = true

        setupHierarchy()
        installSelectionCopySupport()
        registerForDraggedTypes([.fileURL, .string])
    }

    private static func resolvedFilePath(for url: URL) -> String? {
        guard url.isFileURL else { return nil }
        let resolved = (url as NSURL).filePathURL ?? url.standardizedFileURL
        let path = resolved.path
        return path.isEmpty ? nil : path
    }

    static func pasteText(from pasteboard: NSPasteboard, fileURLsOnly: Bool = false) -> String? {
        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty {
            let escaped = urls.compactMap { resolvedFilePath(for: $0).map(ShellEscape.escape) }
            if !escaped.isEmpty {
                return escaped.joined(separator: " ")
            }
        }
        let parts: [String] = (pasteboard.pasteboardItems ?? []).compactMap { item in
            if let plist = item.propertyList(forType: .fileURL),
               let url = NSURL(pasteboardPropertyList: plist, ofType: .fileURL) as URL?,
               let path = resolvedFilePath(for: url) {
                return ShellEscape.escape(path)
            }
            if fileURLsOnly { return nil }
            return item.string(forType: .string)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard let types = sender.draggingPasteboard.types else { return [] }
        if types.contains(.fileURL) || types.contains(.string) {
            return .copy
        }
        return []
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        draggingEntered(sender)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        draggingEntered(sender) != []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let joined = Self.pasteText(from: sender.draggingPasteboard), !joined.isEmpty else {
            return false
        }
        restoreAppropriateFirstResponder()
        DispatchQueue.main.async { [weak self] in
            self?.onPasteTextToTerminal?(joined)
        }
        return true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    isolated deinit {
        clockTimer?.invalidate()
        nativeDictationClockTimer?.invalidate()
        pendingRenderWorkItem?.cancel()
        if let selectionObserver {
            NotificationCenter.default.removeObserver(selectionObserver)
        }
        if let windowResignObserver {
            NotificationCenter.default.removeObserver(windowResignObserver)
        }
        if let selectionKeyMonitor {
            NSEvent.removeMonitor(selectionKeyMonitor)
        }
        if let editorOutsideClickMonitor {
            NSEvent.removeMonitor(editorOutsideClickMonitor)
        }
        if let optionMenuKeyMonitor {
            NSEvent.removeMonitor(optionMenuKeyMonitor)
        }
        if let imageViewerKeyMonitor {
            NSEvent.removeMonitor(imageViewerKeyMonitor)
        }
        agentUi.removeHudPopoverMonitors()
    }

    func installSelectionCopySupport() {
        selectionObserver = NotificationCenter.default.addObserver(
            forName: NSTextView.didChangeSelectionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let textView = notification.object as? NSTextView else { return }
            MainActor.assumeIsolated {
                self?.handleFieldEditorSelectionChanged(textView)
            }
        }
        windowResignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let resignedWindow = notification.object as? NSWindow
            MainActor.assumeIsolated {
                guard let self, let win = self.window, resignedWindow === win else { return }
                self.dismissActiveOptionMenu()
            }
        }
        selectionKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let consumed = MainActor.assumeIsolated {
                self?.handleSelectionKeyDown(event) == nil
            }
            return consumed ? nil : event
        }
        editorOutsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
            MainActor.assumeIsolated {
                if event.type == .leftMouseDown {
                    self?.handleEditorOutsideMouseDown(event)
                } else if event.type == .leftMouseUp {
                    self?.handleEditorOutsideMouseUp(event)
                }
            }
            return event
        }
    }

    private func activeOutsideClickEditorTarget() -> (surfaceId: String, nodeId: String, rawAction: String, view: NSView)? {
        guard !isHidden,
              let surface = session.activeSurface,
              surface.listen,
              let focusedId = surface.document.focusedId,
              let node = surface.document.node(focusedId),
              !node.isHidden,
              node.kind == "editor" || node.kind == "input",
              let rawAction = node.props["actions"]?["outside"]?.stringValue,
              !rawAction.isEmpty else {
            return nil
        }
        let view: NSView?
        if nativeEditorView.activeNodeId == node.id, nativeEditorBox.superview != nil {
            view = nativeEditorBox
        } else if let fe = focusedEditorView, fe.superview != nil {
            view = fe
        } else {
            view = findDescendantView(withIdentifier: "tsp:\(node.id)", in: self)
        }
        guard let editorView = view else { return nil }
        return (surface.id, node.id, rawAction, editorView)
    }

    private func findDescendantView(withIdentifier rawId: String, in root: NSView) -> NSView? {
        if root.identifier?.rawValue == rawId { return root }
        for sub in root.subviews {
            if let found = findDescendantView(withIdentifier: rawId, in: sub) { return found }
        }
        return nil
    }

    private func isInteractiveClickTarget(_ view: NSView?) -> Bool {
        var cursor = view
        while let v = cursor {
            if v === self { return false }
            if v is TspInteractiveBox || v is TspCodeCopyButton
                || (v is NSControl && !(v is NSTextField) && !(v is NSImageView)) {
                return true
            }
            cursor = v.superview
        }
        return false
    }

    private func emitEditorOutsideAction(surfaceId: String, nodeId: String, rawAction: String) {
        let send: () -> Void = { [weak self] in
            self?.session.sendAction(surfaceId: surfaceId, nodeId: nodeId, rawAction: rawAction)
        }
        if nativeEditorView.activeNodeId == nodeId {
            nativeEditorView.whenEditsAcknowledged(send)
        } else {
            send()
        }
    }

    func handleEditorOutsideMouseDown(_ event: NSEvent) {
        pendingEditorOutsideClick = nil
        guard let window,
              event.window === window,
              activeOptionMenu == nil,
              imageViewer == nil,
              let target = activeOutsideClickEditorTarget() else {
            return
        }
        let localPt = target.view.convert(event.locationInWindow, from: nil)
        guard !target.view.bounds.contains(localPt) else { return }

        // Interactive controls (e.g. another ask option or Submit) act on mouseDown, so commit the
        // note before their click handler sends its action; plain clicks commit on mouseUp so drags
        // (such as selecting transcript text) never falsely dismiss the field.
        let hitInSurface = hitTest(convert(event.locationInWindow, from: nil))
        if isInteractiveClickTarget(hitInSurface) {
            emitEditorOutsideAction(surfaceId: target.surfaceId, nodeId: target.nodeId, rawAction: target.rawAction)
        } else {
            pendingEditorOutsideClick = (target.surfaceId, target.nodeId, target.rawAction, event.locationInWindow)
        }
    }

    func handleEditorOutsideMouseUp(_ event: NSEvent) {
        guard let pending = pendingEditorOutsideClick else { return }
        pendingEditorOutsideClick = nil
        guard let window,
              event.window === window,
              let target = activeOutsideClickEditorTarget(),
              target.surfaceId == pending.surfaceId,
              target.nodeId == pending.nodeId else {
            return
        }
        let localPt = target.view.convert(event.locationInWindow, from: nil)
        guard !target.view.bounds.contains(localPt) else { return }
        let dist = hypot(event.locationInWindow.x - pending.downPoint.x, event.locationInWindow.y - pending.downPoint.y)
        guard dist <= 6 else { return }
        emitEditorOutsideAction(surfaceId: pending.surfaceId, nodeId: pending.nodeId, rawAction: pending.rawAction)
    }

    func isOurSelectionFieldEditor(_ responder: NSResponder?) -> NSTextView? {
        guard let textView = responder as? NSTextView,
              let label = textView.delegate as? TspSelectableLabel,
              label.isDescendant(of: self) else {
            return nil
        }
        return textView
    }

    func handleFieldEditorSelectionChanged(_ textView: NSTextView) {
        guard !isHidden, isOurSelectionFieldEditor(textView) != nil else { return }
        let range = textView.selectedRange()
        guard range.length > 0 else {
            selectionFlashWorkItem?.cancel()
            selectionFlashWorkItem = nil
            return
        }
        let nsString = textView.string as NSString
        guard range.location + range.length <= nsString.length else { return }
        let selected = TspTextFormatter.removingJoiners(nsString.substring(with: range))
        guard !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              selected != lastCopiedSelection else { return }
        lastCopiedSelection = selected
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(selected, forType: .string)

        // Debounce green blink until drag settles so selection gives a clean copy signal without flickering.
        selectionFlashWorkItem?.cancel()
        let work = DispatchWorkItem { [weak textView] in
            guard let textView, textView.selectedRange().length > 0 else { return }
            let originalAttrs = textView.selectedTextAttributes
            textView.selectedTextAttributes = [
                .backgroundColor: TspPalette.success.withAlphaComponent(0.28),
                .foregroundColor: TspPalette.success,
            ]
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak textView] in
                textView?.selectedTextAttributes = originalAttrs
            }
        }
        selectionFlashWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: work)
    }

    func handleSelectionKeyDown(_ event: NSEvent) -> NSEvent? {
        guard !isHidden,
              let window,
              event.window === window else {
            return event
        }
        if hasTranscriptSelection {
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "c" {
                let text = joinedTranscriptSelectionText()
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    copyTextToPasteboard(text)
                    flashTranscriptSelectionGreen()
                }
                return nil
            }
            if event.keyCode == 53 { // Escape
                clearTranscriptSelection()
                return nil
            }
            if !mods.contains(.command) {
                clearTranscriptSelection()
            }
            return event
        }
        guard let fieldEditor = isOurSelectionFieldEditor(window.firstResponder) else {
            return event
        }
        // NEVER swallow Command shortcuts (Cmd+T, Cmd+W, Cmd+C, Cmd+A, etc.) so they fire on the first press.
        if event.modifierFlags.contains(.command) {
            return event
        }
        // Hand non-Command typing right back to the native editor or Ghostty/omp so typing never beeps.
        fieldEditor.setSelectedRange(NSRange(location: 0, length: 0))
        if !focusNativeEditorIfEligible() {
            onRequestTerminalFirstResponder?()
        }
        if let target = window.firstResponder, target !== fieldEditor {
            target.keyDown(with: event)
            return nil
        }
        return event
    }

    // MARK: - Cross-Block Transcript Selection

    func clearTranscriptSelection() {
        transcriptAutoScrollTimer?.invalidate()
        transcriptAutoScrollTimer = nil
        transcriptFlashWorkItem?.cancel()
        transcriptFlashWorkItem = nil
        for entry in transcriptSelectionEntries {
            entry.label.transcriptSelectionRange = nil
            entry.label.transcriptSelectionColor = nil
        }
        transcriptSelectionEntries.removeAll()
        transcriptDragState = nil
    }

    func beginTranscriptSelectionDrag(from event: NSEvent, initialLabel: TspSelectableLabel?) {
        clearTranscriptSelection()
        if let fe = isOurSelectionFieldEditor(window?.firstResponder) {
            fe.setSelectedRange(NSRange(location: 0, length: 0))
        }
        let winPt = event.locationInWindow
        let docPt = mainDocumentView.convert(winPt, from: nil)
        transcriptDragState = TranscriptDragState(
            downPointInWindow: winPt,
            anchorPointInDoc: docPt,
            initialLabel: initialLabel,
            hasDragged: false,
            lastWindowPoint: winPt
        )
    }

    func updateTranscriptSelectionDrag(with event: NSEvent) {
        guard var state = transcriptDragState else { return }
        let winPt = event.locationInWindow
        state.lastWindowPoint = winPt
        if !state.hasDragged {
            let dist = hypot(winPt.x - state.downPointInWindow.x, winPt.y - state.downPointInWindow.y)
            guard dist > 3 else {
                transcriptDragState = state
                return
            }
            state.hasDragged = true
            startTranscriptAutoScrollTimer()
        }
        transcriptDragState = state
        let currentDocPt = mainDocumentView.convert(winPt, from: nil)
        applyTranscriptSelection(from: state.anchorPointInDoc, to: currentDocPt)
    }

    func endTranscriptSelectionDrag(with event: NSEvent) {
        guard let state = transcriptDragState else { return }
        transcriptAutoScrollTimer?.invalidate()
        transcriptAutoScrollTimer = nil
        transcriptDragState = nil

        if !state.hasDragged {
            clearTranscriptSelection()
            if let label = state.initialLabel {
                let localPt = label.convert(state.downPointInWindow, from: nil)
                if let hit = label.linkHit(at: localPt) {
                    let fallback = hit.toolTip ?? TspTextFormatter.removingJoiners(hit.text)
                    let handled = handleMarkdownLink(
                        hit.link,
                        in: nil,
                        at: hit.charIndex,
                        sourceLabel: label,
                        labelRange: hit.range,
                        labelFallbackText: fallback
                    )
                    if !handled,
                       let url = (hit.link as? URL) ?? (hit.link as? String).flatMap({ URL(string: $0) }) {
                        NSWorkspace.shared.open(url)
                    }
                    return
                }
            }
            restoreAppropriateFirstResponder()
            return
        }

        let currentDocPt = mainDocumentView.convert(event.locationInWindow, from: nil)
        applyTranscriptSelection(from: state.anchorPointInDoc, to: currentDocPt)
        let text = joinedTranscriptSelectionText()
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            copyTextToPasteboard(text)
            flashTranscriptSelectionGreen()
        } else {
            clearTranscriptSelection()
        }
    }

    private func startTranscriptAutoScrollTimer() {
        guard transcriptAutoScrollTimer == nil else { return }
        transcriptAutoScrollTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stepTranscriptAutoScroll()
            }
        }
    }

    private func stepTranscriptAutoScroll() {
        guard let state = transcriptDragState, state.hasDragged else {
            transcriptAutoScrollTimer?.invalidate()
            transcriptAutoScrollTimer = nil
            return
        }
        let clip = mainScrollView.contentView
        let ptInClip = clip.convert(state.lastWindowPoint, from: nil)
        let vis = clip.bounds
        let delta: CGFloat
        if ptInClip.y < vis.minY {
            delta = max(-24, (ptInClip.y - vis.minY) * 0.35)
        } else if ptInClip.y > vis.maxY {
            delta = min(24, (ptInClip.y - vis.maxY) * 0.35)
        } else {
            return
        }
        let maxY = max(0, mainDocumentView.frame.height - vis.height)
        let nextY = max(0, min(maxY, vis.origin.y + delta))
        guard abs(nextY - vis.origin.y) > 0.5 else { return }
        clip.scroll(to: NSPoint(x: vis.origin.x, y: nextY))
        mainScrollView.reflectScrolledClipView(clip)
        let currentDocPt = mainDocumentView.convert(state.lastWindowPoint, from: nil)
        applyTranscriptSelection(from: state.anchorPointInDoc, to: currentDocPt)
    }

    private func collectSelectableLabels(in root: NSView, into out: inout [TspSelectableLabel]) {
        guard !root.isHidden, root.alphaValue > 0.01 else { return }
        if let label = root as? TspSelectableLabel {
            if label.isSelectable, label.attributedStringValue.length > 0 {
                out.append(label)
            }
            return
        }
        for sub in root.subviews {
            collectSelectableLabels(in: sub, into: &out)
        }
    }

    private func applyTranscriptSelection(from anchorDocPt: NSPoint, to currentDocPt: NSPoint) {
        let startPt: NSPoint
        let endPt: NSPoint
        if anchorDocPt.y < currentDocPt.y - 1 || (abs(anchorDocPt.y - currentDocPt.y) <= 1 && anchorDocPt.x <= currentDocPt.x) {
            startPt = anchorDocPt
            endPt = currentDocPt
        } else {
            startPt = currentDocPt
            endPt = anchorDocPt
        }

        var labels: [TspSelectableLabel] = []
        collectSelectableLabels(in: mainStack, into: &labels)

        var newEntries: [(label: TspSelectableLabel, range: NSRange)] = []
        var newMap: [ObjectIdentifier: NSRange] = [:]

        for label in labels {
            let frame = label.convert(label.bounds, to: mainDocumentView)
            guard !frame.isEmpty else { continue }
            let length = label.attributedStringValue.length
            guard length > 0 else { continue }

            // Completely above selection start or completely below selection end.
            if frame.maxY <= startPt.y || frame.minY >= endPt.y {
                // Single-line horizontal drag inside this label is still possible if startPt/endPt lie in its Y band.
                if !(startPt.y >= frame.minY && startPt.y <= frame.maxY)
                    && !(endPt.y >= frame.minY && endPt.y <= frame.maxY) {
                    continue
                }
            }

            let startInsideY = startPt.y >= frame.minY && startPt.y <= frame.maxY
            let endInsideY = endPt.y >= frame.minY && endPt.y <= frame.maxY

            let selStart: Int
            let selEnd: Int
            if startInsideY && endInsideY {
                let minX = min(startPt.x, endPt.x)
                let maxX = max(startPt.x, endPt.x)
                if frame.maxX <= minX || frame.minX >= maxX {
                    continue
                }
                let localA = label.convert(anchorDocPt, from: mainDocumentView)
                let localB = label.convert(currentDocPt, from: mainDocumentView)
                selStart = label.insertionIndex(at: localA)
                selEnd = label.insertionIndex(at: localB)
            } else {
                if startInsideY && frame.maxX <= startPt.x { continue }
                if endInsideY && frame.minX >= endPt.x { continue }

                if startPt.y < frame.minY || (startInsideY && startPt.x <= frame.minX) {
                    selStart = 0
                } else if startInsideY {
                    selStart = label.insertionIndex(at: label.convert(startPt, from: mainDocumentView))
                } else {
                    continue
                }

                if endPt.y > frame.maxY || (endInsideY && endPt.x >= frame.maxX) {
                    selEnd = length
                } else if endInsideY {
                    selEnd = label.insertionIndex(at: label.convert(endPt, from: mainDocumentView))
                } else {
                    continue
                }
            }

            let lo = max(0, min(selStart, selEnd))
            let hi = min(length, max(selStart, selEnd))
            if hi > lo {
                let range = NSRange(location: lo, length: hi - lo)
                newEntries.append((label, range))
                newMap[ObjectIdentifier(label)] = range
            }
        }

        for old in transcriptSelectionEntries {
            if newMap[ObjectIdentifier(old.label)] == nil {
                old.label.transcriptSelectionRange = nil
                old.label.transcriptSelectionColor = nil
            }
        }
        for entry in newEntries {
            entry.label.transcriptSelectionColor = nil
            entry.label.transcriptSelectionRange = entry.range
        }
        transcriptSelectionEntries = newEntries
    }

    private func enclosingTable(of view: NSView) -> NSView? {
        var cur: NSView? = view.superview
        while let v = cur, v !== mainStack {
            if v is TspTableContainerView || v is TspGridTableView { return v }
            cur = v.superview
        }
        return nil
    }

    func joinedTranscriptSelectionText() -> String {
        guard !transcriptSelectionEntries.isEmpty else { return "" }
        var result = ""
        var prevFrame: NSRect?
        var prevTable: NSView?

        for entry in transcriptSelectionEntries {
            let ns = entry.label.attributedStringValue.string as NSString
            guard entry.range.location >= 0, NSMaxRange(entry.range) <= ns.length else { continue }
            let chunk = TspTextFormatter.removingJoiners(ns.substring(with: entry.range))
            guard !chunk.isEmpty else { continue }
            let frame = entry.label.convert(entry.label.bounds, to: mainDocumentView)
            let table = enclosingTable(of: entry.label)

            if let prev = prevFrame {
                let sameRow = abs(prev.midY - frame.midY) < 6
                if let table, table === prevTable {
                    result += sameRow ? "\t" : "\n"
                } else if sameRow {
                    result += " "
                } else if frame.minY - prev.maxY <= 4 {
                    result += "\n"
                } else {
                    result += "\n\n"
                }
            }
            result += chunk
            prevFrame = frame
            prevTable = table
        }
        return result
    }

    private func flashTranscriptSelectionGreen() {
        transcriptFlashWorkItem?.cancel()
        let entries = transcriptSelectionEntries
        guard !entries.isEmpty else { return }
        let green = TspPalette.success.withAlphaComponent(0.28)
        for entry in entries {
            entry.label.transcriptSelectionColor = green
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            for entry in self.transcriptSelectionEntries {
                entry.label.transcriptSelectionColor = nil
            }
        }
        transcriptFlashWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
    }

    func containsFirstResponder(in window: NSWindow?) -> Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        return responder === self || responder.isDescendant(of: self)
    }

    private func isNativeEditorDisabledForAsk(in doc: TspDocument) -> Bool {
        guard let nodeId = nativeEditorView.activeNodeId,
              let node = doc.node(nodeId) else {
            return false
        }
        return isDockComposerDisabledForAsk(node, in: doc)
    }

    @discardableResult
    func focusNativeEditorIfEligible() -> Bool {
        guard !isFocusingNativeEditor,
              !isHidden,
              isUsingNativeEditor,
              let surface = session.activeSurface,
              surface.drawsInline,
              surface === session.inputSurface,
              !session.hasModalLayerOverlay,
              !isNativeEditorDisabledForAsk(in: surface.document),
              let window,
              nativeEditorBox.window === window else {
            return false
        }
        isFocusingNativeEditor = true
        defer { isFocusingNativeEditor = false }
        if window.firstResponder !== nativeEditorView {
            _ = window.makeFirstResponder(nativeEditorView)
        }
        return window.firstResponder === nativeEditorView
    }

    func copyTextToPasteboard(_ text: String, pasteboard: NSPasteboard = .general) {
        lastCopiedSelection = ""
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    func restoreAppropriateFirstResponder() {
        if !focusNativeEditorIfEligible() {
            onRequestTerminalFirstResponder?()
        }
    }
    func setOccluded(_ occluded: Bool, catchUpStaggerIndex: Int = 0) {
        guard isViewOccluded != occluded else { return }
        isViewOccluded = occluded
        // Drop targets follow occlusion (see `GhosttySurfaceView.setOccluded`).
        if occluded {
            nativeEditorView.releaseActiveHold()
            unregisterDraggedTypes()
            nativeEditorView.unregisterDraggedTypes()
            stopClockTimer()
            stopNativeDictationClockTimer()
            closeChecklistPopover()
            clearHoverState()
            pendingRenderWorkItem?.cancel()
            pendingRenderWorkItem = nil
            if renderScheduled {
                renderScheduled = false
                needsRenderWhenVisible = true
            }
            return
        }
        registerForDraggedTypes([.fileURL, .string])
        nativeEditorView.updateDragTypeRegistration()
        nativeEditorView.registerForDraggedTypes([.fileURL, .string])
        if needsRenderWhenVisible {
            needsRenderWhenVisible = false
            if session.activeSurface == nil {
                if !isHidden {
                    renderNow()
                }
            } else {
                scheduleVisibilityCatchUpRender(staggerIndex: catchUpStaggerIndex)
            }
        } else if !isHidden, session.activeSurface != nil {
            if mainFollowsBottom, session.activeSurface?.drawsInline == true {
                let clip = mainScrollView.contentView
                if mainContentView.frame.height - (clip.bounds.origin.y + clip.bounds.height) > 1 {
                    scrollMainToBottom()
                }
            }
            updateMainItemMounting(force: true)
            let needsClock = hasLiveClockNodes || dockHasLiveClockNodes
                || (!isUsingNativeEditor && session.activeSurface?.document.focusedId != nil)
            updateClockTimer(needed: needsClock)
            updateNativeDictationClockTimer()
        }
    }

    private func scheduleVisibilityCatchUpRender(staggerIndex: Int) {
        pendingRenderWorkItem?.cancel()
        renderScheduled = true
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isViewOccluded else { return }
            self.pendingRenderWorkItem = nil
            self.renderNow()
        }
        pendingRenderWorkItem = work
        if staggerIndex <= 0 {
            DispatchQueue.main.async(execute: work)
        } else {
            DispatchQueue.main.asyncAfter(
                deadline: .now() + .milliseconds(min(64, staggerIndex * 16)),
                execute: work
            )
        }
    }

    func invalidateDockForChromeUpdate() {
        guard !isHidden else { return }
        lastDockSubtreeVersion = 0
        lastDockStructuralSignature = ""
        scheduleRender()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerTrackingArea {
            removeTrackingArea(pointerTrackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        pointerTrackingArea = area
        if let dynamicToolTipTag {
            removeToolTip(dynamicToolTipTag)
            self.dynamicToolTipTag = nil
        }
        if !bounds.isEmpty {
            dynamicToolTipTag = addToolTip(bounds, owner: self, userData: nil)
        }
    }

    @objc func view(
        _ view: NSView,
        stringForToolTip tag: NSView.ToolTipTag,
        point: NSPoint,
        userData data: UnsafeMutableRawPointer?
    ) -> String {
        guard !isHidden, !isViewOccluded else { return "" }
        var cur: NSView? = hitTest(point)
        while let v = cur, v !== self {
            if let tip = v.tspDynamicToolTip, !tip.isEmpty {
                return tip
            }
            cur = v.superview
        }
        return ""
    }

    override func mouseEntered(with event: NSEvent) {
        guard !isHidden, !isViewOccluded else { return }
        updatePointerHover(atWindowPoint: event.locationInWindow)
    }

    override func mouseMoved(with event: NSEvent) {
        guard !isHidden, !isViewOccluded else { return }
        updatePointerHover(atWindowPoint: event.locationInWindow)
    }

    override func cursorUpdate(with event: NSEvent) {
        guard !isHidden, !isViewOccluded else { return }
        updatePointerHover(atWindowPoint: event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        clearHoverState()
    }

    func clearHoverState() {
        if let prev = hoveredCopyButton {
            prev.setPointerHovered(false)
            hoveredCopyButton = nil
        }
        hoveredLinkLabel?.clearLinkHover()
        hoveredLinkLabel = nil
        // Scrolls clear hover too; a table still under the pointer (e.g. while its axis is
        // undecided at the start of a swipe) keeps its scroller.
        if let table = hoveredScrollTable, isHidden || isViewOccluded || !table.containsPointer {
            table.isPointerInside = false
            hoveredScrollTable = nil
        }
        TspHoverRevealContainer.handlePointerExit(from: self)
        if pointerCursorOverridden {
            pointerCursorOverridden = false
            setPointerCursor(.arrow)
        }
    }

    private(set) var lastPointerCursor: NSCursor = .arrow

    /// The cursor is system-wide: only the active app may change it, so background, `--no-activate`,
    /// and test processes receiving (synthesized) hover events never restyle the user's pointer.
    private func setPointerCursor(_ cursor: NSCursor) {
        lastPointerCursor = cursor
        guard NSApp.isActive else { return }
        cursor.set()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        guard let hit,
              activeOptionMenu == nil,
              hit.isDescendant(of: mainScrollView),
              let active = TspHoverRevealContainer.currentHovered,
              active.isDescendant(of: mainScrollView),
              let revealed = active.revealedView,
              revealed.alphaValue > 0.01,
              let revealedSuper = revealed.superview
        else { return hit }
        let localPt = convert(point, from: superview)
        let clip = mainScrollView.contentView
        guard clip.bounds.contains(clip.convert(localPt, from: self)) else { return hit }
        let ptInRevealedSuper = revealedSuper.convert(localPt, from: self)
        if let pillHit = revealed.hitTest(ptInRevealedSuper) {
            return pillHit
        }
        return hit
    }

    func updatePointerHover(atWindowPoint windowPoint: NSPoint) {
        let localPt = convert(windowPoint, from: nil)
        guard bounds.contains(localPt) else {
            clearHoverState()
            return
        }
        let hit = hitTest(superview?.convert(windowPoint, from: nil) ?? localPt)
        var copyButton: TspCodeCopyButton?
        var hoverContainer: TspHoverRevealContainer?
        var clickableBox: TspInteractiveBox?
        var overTextInput = false
        var selectableLabel: TspSelectableLabel?
        var scrollTable: TspHorizontalScrollView?

        var cur: NSView? = hit
        while let v = cur, v !== self {
            if scrollTable == nil, let table = v as? TspHorizontalScrollView {
                scrollTable = table
            }
            if copyButton == nil, let btn = v as? TspCodeCopyButton {
                copyButton = btn
            }
            if hoverContainer == nil, let hc = v as? TspHoverRevealContainer {
                hoverContainer = hc
            }
            if clickableBox == nil, let box = v as? TspInteractiveBox, box.onClick != nil {
                clickableBox = box
                if box.isTextEntry {
                    overTextInput = true
                }
            }
            if v is TspEditorTextView {
                overTextInput = true
            } else if selectableLabel == nil, let label = v as? TspSelectableLabel, label.isSelectable {
                selectableLabel = label
            }
            cur = v.superview
        }

        if hoveredCopyButton !== copyButton {
            hoveredCopyButton?.setPointerHovered(false)
            copyButton?.setPointerHovered(true)
            hoveredCopyButton = copyButton
        }
        TspHoverRevealContainer.handlePointerHover(container: hoverContainer, windowPoint: windowPoint)
        if hoveredScrollTable !== scrollTable {
            hoveredScrollTable?.isPointerInside = false
            scrollTable?.isPointerInside = true
            hoveredScrollTable = scrollTable
        }

        if hoveredLinkLabel !== selectableLabel {
            hoveredLinkLabel?.clearLinkHover()
            hoveredLinkLabel = selectableLabel
        }
        let labelHit: TspSelectableLabel.PointerHit = selectableLabel.map {
            $0.updatePointerHover(at: $0.convert(localPt, from: self))
        } ?? .none
        let overLink = labelHit == .link
        let overText = overTextInput || (labelHit == .text)
        let wantsHand = (copyButton != nil) || overLink || (clickableBox != nil && !overText)
        let desired: NSCursor = wantsHand ? .pointingHand : (overText ? .iBeam : .arrow)
        pointerCursorOverridden = (desired !== NSCursor.arrow)
        setPointerCursor(desired)
    }

    func setupNativeEditor() {
        nativeEditorBox.translatesAutoresizingMaskIntoConstraints = false
        nativeEditorBox.wantsLayer = true
        nativeEditorBox.layer?.backgroundColor = TspPalette.editorBg.cgColor
        nativeEditorBox.layer?.cornerRadius = 10
        nativeEditorBox.layer?.borderWidth = 0
        nativeEditorBox.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        nativeEditorScroll.translatesAutoresizingMaskIntoConstraints = false
        nativeEditorScroll.drawsBackground = false
        nativeEditorScroll.hasVerticalScroller = true
        nativeEditorScroll.hasHorizontalScroller = false
        nativeEditorScroll.autohidesScrollers = true
        nativeEditorScroll.scrollerStyle = .overlay
        nativeEditorScroll.borderType = .noBorder
        nativeEditorScroll.automaticallyAdjustsContentInsets = false
        nativeEditorScroll.contentInsets = NSEdgeInsetsZero
        nativeEditorScroll.scrollerInsets = NSEdgeInsetsZero


        nativeEditorView.isEditable = true
        nativeEditorView.isSelectable = true
        nativeEditorView.isRichText = false
        nativeEditorView.importsGraphics = false
        nativeEditorView.allowsUndo = false
        nativeEditorView.isAutomaticQuoteSubstitutionEnabled = false
        nativeEditorView.isAutomaticDashSubstitutionEnabled = false
        nativeEditorView.isAutomaticTextReplacementEnabled = false
        nativeEditorView.isAutomaticSpellingCorrectionEnabled = false
        nativeEditorView.isContinuousSpellCheckingEnabled = false
        nativeEditorView.isGrammarCheckingEnabled = false
        nativeEditorView.drawsBackground = false
        nativeEditorView.insertionPointColor = TspPalette.fg
        nativeEditorView.selectedTextAttributes = [
            .backgroundColor: TspPalette.editorSelectionBg,
            .foregroundColor: NSColor(srgbRed: 0.96, green: 0.96, blue: 0.96, alpha: 1),
        ]
        let minHeight = nativeEditorMinHeight
        nativeEditorView.textContainerInset = NSSize(width: 8, height: Self.nativeEditorVerticalInset)
        nativeEditorView.isVerticallyResizable = true
        nativeEditorView.isHorizontallyResizable = false
        nativeEditorView.minSize = NSSize(width: 0, height: minHeight)
        nativeEditorView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        nativeEditorView.autoresizingMask = [.width]
        nativeEditorView.textContainer?.lineFragmentPadding = 0
        nativeEditorView.textContainer?.widthTracksTextView = true
        nativeEditorView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        nativeEditorView.registerForDraggedTypes([.fileURL, .string])
        nativeEditorView.applyDefaultTypingAttributes()

        nativeEditorView.hasCaretAnchoredOverlay = { [weak self] in
            self?.session.hasCaretAnchoredOverlay ?? false
        }
        nativeEditorView.onAcceptAutocomplete = { [weak self] in
            self?.session.acceptSelectedAutocomplete() ?? false
        }
        nativeEditorView.onSendOverlayArrow = { [weak self] isUp in
            self?.session.sendOverlayArrow(up: isUp)
        }
        nativeEditorView.onEdit = { [weak self] sf, id, from, to, text, cursor, len in
            self?.session.sendEdit(surfaceId: sf, nodeId: id, from: from, to: to, text: text, cursor: cursor, len: len)
        }
        nativeEditorView.onUndo = { [weak self] sf, id in
            self?.session.sendUndo(surfaceId: sf, nodeId: id)
        }
        nativeEditorView.onHold = { [weak self] sf, id, key, on in
            self?.session.sendHold(surfaceId: sf, nodeId: id, key: key, on: on)
        }
        nativeEditorView.onNativeSpaceHoldStart = { [weak self] sf, id in
            guard let self,
                  let surface = self.session.activeSurface,
                  surface.id == sf else { return nil }
            return self.onNativeSpaceHoldStart?(sf, surface.incarnation, id)
        }
        nativeEditorView.onNativeSpaceHoldEnd = { [weak self] token in
            self?.onNativeSpaceHoldEnd?(token)
        }
        nativeEditorView.onSettleDictationBeforeSubmit = { [weak self] in
            self?.onSettleDictationBeforeSubmit?()
        }
        nativeEditorView.onDictationAnchorInvalidated = { [weak self] sessionID in
            self?.onDictationAnchorInvalidated?(sessionID)
        }
        nativeEditorView.isLiveOmpInput = { [weak self] in
            self?.session.isLiveOmpInput ?? false
        }
        nativeEditorView.onTrayKeyDown = { [weak self] event in
            self?.handleTrayKeyDown(event) ?? false
        }
        nativeEditorView.onExitTrayMode = { [weak self] in
            self?.exitTrayMode()
        }
        nativeEditorView.onDidResignFirstResponder = { [weak self] in
            guard let self, !self.isBuildingDock else { return }
            self.exitTrayMode()
        }
        nativeEditorView.onForwardKey = { [weak self] event in
            self?.onForwardKeyToTerminal?(event)
        }
        nativeEditorView.onSendRawPty = { [weak self] data in
            self?.session.sendRawPty(data)
        }
        nativeEditorView.onDismissOverlays = { [weak self] in
            self?.dismissActiveOptionMenu()
        }
        nativeEditorView.onForwardTerminalAction = { [weak self] action in
            self?.onForwardTerminalAction?(action)
        }
        nativeEditorView.onPasteTextToTerminal = { [weak self] text in
            self?.onPasteTextToTerminal?(text)
        }
        nativeEditorView.onForwardPasteAction = { [weak self] in
            self?.onForwardPasteAction?()
        }
        nativeEditorView.onLocalTypingActivity = { [weak self] in
            self?.lastUserTypingUptime = ProcessInfo.processInfo.systemUptime
        }
        nativeEditorView.onPageScroll = { [weak self] up in
            self?.scrollMainPage(up: up)
        }
        nativeEditorView.onSubmit = { [weak self] in
            guard let self, self.session.activeSurface?.drawsInline == true else { return }
            self.scrollMainToBottom()
        }
        nativeEditorView.onContentHeightChanged = { [weak self] in
            guard let self else { return }
            let wasNearBottom = (self.session.activeSurface?.drawsInline == true) && self.mainFollowsBottom
            let savedOrigin = self.mainScrollView.contentView.bounds.origin
            if self.updateNativeEditorHeightAndPlaceholder() {
                self.layoutSubtreeIfNeeded()
                self.normalizeNativeEditorScrollAndFrame()
                if wasNearBottom {
                    self.scrollMainToBottom()
                } else {
                    let clip = self.mainScrollView.contentView
                    let maxY = max(0, self.mainContentView.frame.height - clip.bounds.height)
                    let clampedY = min(max(0, savedOrigin.y), maxY)
                    if abs(clip.bounds.origin.y - clampedY) > 0.5 {
                        clip.scroll(to: NSPoint(x: savedOrigin.x, y: clampedY))
                        self.mainScrollView.reflectScrolledClipView(clip)
                    }
                }
            }
        }
        nativeEditorView.onDidBecomeFirstResponder = { [weak self] in
            guard let self else { return }
            if let doc = self.session.activeSurface?.document,
               self.isNativeEditorDisabledForAsk(in: doc) {
                self.isUsingNativeEditor = false
                self.onRequestTerminalFirstResponder?()
                return
            }
            if self.session.activeSurface?.drawsInline == true,
               !self.session.hasModalLayerOverlay,
               self.nativeEditorBox.superview != nil {
                self.isUsingNativeEditor = true
            }
            if let sf = self.nativeEditorView.activeSurfaceId,
               let nodeId = self.nativeEditorView.activeNodeId,
               let doc = self.session.activeSurface?.document,
               self.keyboardEditorId(forFocus: doc.focusedId, in: doc) != nodeId {
                self.session.sendFocus(surfaceId: sf, nodeId: nodeId)
            }
            self.onEditorDidFocus?()
        }
        nativeEditorView.onDidDrop = { [weak self] in
            self?.restoreAppropriateFirstResponder()
        }

        nativeEditorScroll.documentView = nativeEditorView

        nativeEditorPlaceholder.translatesAutoresizingMaskIntoConstraints = false
        nativeEditorPlaceholder.drawsBackground = false
        nativeEditorPlaceholder.isBordered = false
        nativeEditorPlaceholder.isEditable = false
        nativeEditorPlaceholder.isSelectable = false
        nativeEditorPlaceholder.lineBreakMode = .byTruncatingTail
        nativeEditorPlaceholder.maximumNumberOfLines = 1
        nativeEditorPlaceholder.font = TspPalette.unscaledBodyFont(size: 14)
        nativeEditorPlaceholder.textColor = TspPalette.dim
        nativeEditorPlaceholder.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        nativeEditorBox.addSubview(nativeEditorScroll)
        nativeEditorBox.addSubview(nativeEditorPlaceholder)

        let heightConstraint = nativeEditorBox.heightAnchor.constraint(equalToConstant: minHeight)
        nativeEditorHeightConstraint = heightConstraint

        NSLayoutConstraint.activate([
            heightConstraint,
            nativeEditorScroll.leadingAnchor.constraint(equalTo: nativeEditorBox.leadingAnchor),
            nativeEditorScroll.trailingAnchor.constraint(equalTo: nativeEditorBox.trailingAnchor),
            nativeEditorScroll.topAnchor.constraint(equalTo: nativeEditorBox.topAnchor),
            nativeEditorScroll.bottomAnchor.constraint(equalTo: nativeEditorBox.bottomAnchor),
            nativeEditorPlaceholder.leadingAnchor.constraint(equalTo: nativeEditorBox.leadingAnchor, constant: 8),
            nativeEditorPlaceholder.trailingAnchor.constraint(lessThanOrEqualTo: nativeEditorBox.trailingAnchor, constant: -8),
            nativeEditorPlaceholder.topAnchor.constraint(equalTo: nativeEditorBox.topAnchor, constant: 7),
        ])
    }

    private func measuredNativeEditorContentHeight() -> CGFloat? {
        guard !nativeEditorView.string.isEmpty,
              let lm = nativeEditorView.layoutManager,
              let tc = nativeEditorView.textContainer,
              nativeEditorView.bounds.width >= 40,
              tc.containerSize.width >= 40 else {
            return nil
        }
        lm.ensureLayout(for: tc)
        return ceil(lm.usedRect(for: tc).height + nativeEditorView.textContainerInset.height * 2)
    }

    func normalizeNativeEditorScrollAndFrame() {
        if nativeEditorScroll.automaticallyAdjustsContentInsets {
            nativeEditorScroll.automaticallyAdjustsContentInsets = false
        }
        let insets = nativeEditorScroll.contentInsets
        if insets.top != 0 || insets.bottom != 0 || insets.left != 0 || insets.right != 0 {
            nativeEditorScroll.contentInsets = NSEdgeInsetsZero
        }
        let contentSize = nativeEditorScroll.contentSize
        if contentSize.width > 1 {
            var frame = nativeEditorView.frame
            let contentHeight: CGFloat
            if nativeEditorView.string.isEmpty {
                contentHeight = contentSize.height
            } else if let measured = measuredNativeEditorContentHeight() {
                contentHeight = max(contentSize.height, measured)
            } else {
                contentHeight = max(contentSize.height, frame.size.height)
            }
            if frame.origin != .zero || abs(frame.size.width - contentSize.width) > 0.5 || abs(frame.size.height - contentHeight) > 0.5 {
                frame.origin = .zero
                frame.size.width = contentSize.width
                frame.size.height = contentHeight
                nativeEditorView.frame = frame
            }
        }
        let clip = nativeEditorScroll.contentView
        let fitsWithoutScroll = nativeEditorView.string.isEmpty
            || nativeEditorView.frame.height <= contentSize.height + 1
        if fitsWithoutScroll && (abs(clip.bounds.origin.x) > 0.5 || abs(clip.bounds.origin.y) > 0.5) {
            clip.scroll(to: .zero)
            nativeEditorScroll.reflectScrolledClipView(clip)
        }
    }

    @discardableResult
    func updateNativeEditorHeightAndPlaceholder() -> Bool {
        normalizeNativeEditorScrollAndFrame()
        let minHeight = nativeEditorMinHeight
        let maxHeight = nativeEditorMaxHeight
        let isEmpty = nativeEditorView.string.isEmpty
        nativeEditorPlaceholder.isHidden = !isEmpty || nativeEditorView.hasMarkedText() || !nativeEditorView.ghostText.isEmpty
        if isEmpty {
            if nativeEditorHeightConstraint?.constant != minHeight {
                nativeEditorHeightConstraint?.constant = minHeight
                return true
            }
            return false
        }
        guard let usedHeight = measuredNativeEditorContentHeight() else {
            return false
        }
        let clamped = max(minHeight, min(maxHeight, usedHeight))
        if nativeEditorHeightConstraint?.constant != clamped {
            nativeEditorHeightConstraint?.constant = clamped
            return true
        }
        return false
    }

    func setupHierarchy() {
        mainScrollView.translatesAutoresizingMaskIntoConstraints = false
        mainScrollView.drawsBackground = true
        mainScrollView.backgroundColor = TspPalette.canvasBg
        mainScrollView.hasVerticalScroller = true
        mainScrollView.hasHorizontalScroller = false
        mainScrollView.autohidesScrollers = true
        mainScrollView.scrollerStyle = .overlay
        mainScrollView.borderType = .noBorder
        mainScrollView.automaticallyAdjustsContentInsets = false
        mainScrollView.contentInsets = NSEdgeInsetsZero


        mainContentView.translatesAutoresizingMaskIntoConstraints = false
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 4
        mainStack.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 10, right: 8)

        mainContentView.addSubview(mainStack)
        mainScrollView.documentView = mainContentView

        dockSeparator.translatesAutoresizingMaskIntoConstraints = false
        dockSeparator.isHidden = true

        dockContainer.translatesAutoresizingMaskIntoConstraints = false
        dockContainer.wantsLayer = true
        dockContainer.layer?.backgroundColor = TspPalette.canvasBg.cgColor
        setContentCompressionResistancePriority(.init(1), for: .horizontal)
        mainScrollView.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        mainScrollView.setContentHuggingPriority(.init(1), for: .vertical)
        dockContainer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        dockContainer.setContentHuggingPriority(.required, for: .vertical)
        mainStack.setClippingResistancePriority(.init(1), for: .horizontal)
        setupNativeEditor()

        layerHost.translatesAutoresizingMaskIntoConstraints = false
        layerHost.wantsLayer = true
        layerHost.layer?.masksToBounds = true
        layerHost.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        layerHost.setContentCompressionResistancePriority(.init(1), for: .vertical)
        layerHost.setContentHuggingPriority(.init(1), for: .horizontal)
        layerHost.setContentHuggingPriority(.init(1), for: .vertical)

        addSubview(mainScrollView)
        addSubview(dockSeparator)
        addSubview(dockContainer)
        addSubview(layerHost)

        let clipView = mainScrollView.contentView
        // Strictly above yielding dock scroll regions (740) and strictly below NSTextField's
        // default vertical compression resistance (750) so Auto Layout never crushes dock labels
        // or tray action pills to 0pt height when the dock hits its cap.
        let dockMaxHeight = dockContainer.heightAnchor.constraint(lessThanOrEqualTo: heightAnchor, multiplier: 0.48)
        dockMaxHeight.priority = .init(745)
        let dockMinimizeHeight = dockContainer.heightAnchor.constraint(equalToConstant: 0)
        dockMinimizeHeight.priority = .init(50)
        dockMinimizeHeight.isActive = true
        let dockEmptyHeight = dockContainer.heightAnchor.constraint(equalToConstant: 0)
        dockEmptyHeight.isActive = true
        dockEmptyHeightConstraint = dockEmptyHeight
        let dockAskMaxHeight = dockContainer.heightAnchor.constraint(lessThanOrEqualTo: heightAnchor, multiplier: 0.6)
        dockAskMaxHeight.priority = .init(745)
        dockMaxHeightConstraint = dockMaxHeight
        dockAskMaxHeightConstraint = dockAskMaxHeight

        NSLayoutConstraint.activate([
            mainScrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            mainScrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            mainScrollView.topAnchor.constraint(equalTo: topAnchor),
            mainScrollView.bottomAnchor.constraint(equalTo: dockSeparator.topAnchor),

            mainContentView.leadingAnchor.constraint(equalTo: clipView.leadingAnchor),
            mainContentView.trailingAnchor.constraint(equalTo: clipView.trailingAnchor),
            mainContentView.topAnchor.constraint(equalTo: clipView.topAnchor),
            mainContentView.widthAnchor.constraint(equalTo: clipView.widthAnchor),

            mainStack.topAnchor.constraint(equalTo: mainContentView.topAnchor),
            mainStack.bottomAnchor.constraint(equalTo: mainContentView.bottomAnchor),
            dockSeparator.leadingAnchor.constraint(equalTo: leadingAnchor),
            dockSeparator.trailingAnchor.constraint(equalTo: trailingAnchor),
            dockSeparator.heightAnchor.constraint(equalToConstant: 0),
            dockSeparator.bottomAnchor.constraint(equalTo: dockContainer.topAnchor),

            dockContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            dockContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            dockContainer.bottomAnchor.constraint(equalTo: bottomAnchor),
            dockMaxHeight,

            layerHost.leadingAnchor.constraint(equalTo: leadingAnchor),
            layerHost.trailingAnchor.constraint(equalTo: trailingAnchor),
            layerHost.topAnchor.constraint(equalTo: topAnchor),
            layerHost.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        dockContainer.layer?.masksToBounds = true
        mainStack.setContentHuggingPriority(.init(1), for: .horizontal)
        // Explicit constant width updated from `bounds.width` so `mainStack` and `dock` always
        // match identically (capped at `contentMaxWidth`) without ever feeding width constraints
        // back into `NSSplitView`'s divider solver.
        let mainLeading = mainStack.leadingAnchor.constraint(equalTo: mainContentView.leadingAnchor, constant: 0)
        mainStackLeadingConstraint = mainLeading
        mainLeading.isActive = true
        let mainWidth = mainStack.widthAnchor.constraint(equalToConstant: 0)
        mainWidth.priority = .init(999)
        mainStackWidthConstraint = mainWidth
        mainWidth.isActive = true
        clipView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clipView, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.mainClipBoundsDidChange()
            }
        }
        for name in [NSScrollView.willStartLiveScrollNotification, NSScrollView.didLiveScrollNotification] {
            NotificationCenter.default.addObserver(forName: name, object: mainScrollView, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if name == NSScrollView.willStartLiveScrollNotification {
                        self?.isMainLiveScrolling = true
                    }
                    self?.clearHoverState()
                    TspHoverRevealContainer.suppressForScroll()
                }
            }
        }
        NotificationCenter.default.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: mainScrollView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isMainLiveScrolling = false
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        let localPt = convert(event.locationInWindow, from: nil)
        if mainScrollView.frame.contains(localPt), event.clickCount == 1 {
            beginTranscriptSelectionDrag(from: event, initialLabel: nil)
            return
        }
        clearTranscriptSelection()
        restoreAppropriateFirstResponder()
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        if isDraggingTranscriptSelection {
            updateTranscriptSelectionDrag(with: event)
            return
        }
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        if isDraggingTranscriptSelection {
            endTranscriptSelectionDrag(with: event)
            return
        }
        super.mouseUp(with: event)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateContentWidths(forWidth: newSize.width)
        updateLayerOverlayLayouts(forSize: newSize)
    }

    func composerContentLeadingInset(forWidth width: CGFloat? = nil) -> CGFloat {
        let available = max(0, width ?? bounds.width)
        let dockTarget = min(available, Self.contentMaxWidth)
        return max(0, floor((available - dockTarget) / 2)) + 8
    }

    func updateContentWidths(forWidth width: CGFloat? = nil) {
        let available = max(0, width ?? bounds.width)
        let mainAvailable: CGFloat
        if width == nil {
            let clipWidth = mainScrollView.contentView.bounds.width
            mainAvailable = clipWidth > 0 ? min(available, clipWidth) : available
        } else {
            // During `setFrameSize`, `mainScrollView` has not tiled its clip view for `newSize` yet;
            // subtract the reserved legacy scroller strip when one is currently shown so `mainStack`
            // does not momentarily overshoot `mainContentView` before `tile()`/`layout()` runs.
            let scrollerInset: CGFloat
            if mainScrollView.scrollerStyle == .legacy,
               mainScrollView.hasVerticalScroller,
               let scroller = mainScrollView.verticalScroller,
               !scroller.isHidden {
                scrollerInset = NSScroller.scrollerWidth(for: scroller.controlSize, scrollerStyle: .legacy)
            } else {
                scrollerInset = 0
            }
            mainAvailable = max(0, available - scrollerInset)
        }
        let mainTarget = mainIsFullScreenPicker ? mainAvailable : min(mainAvailable, Self.contentMaxWidth)
        let dockTarget = min(available, Self.contentMaxWidth)
        let dockLeading = max(0, floor((available - dockTarget) / 2))
        let mainLeading = mainIsFullScreenPicker ? 0 : min(dockLeading, max(0, mainAvailable - mainTarget))
        if let c = mainStackLeadingConstraint, abs(c.constant - mainLeading) > 0.5 {
            c.constant = mainLeading
        }
        if let c = mainStackWidthConstraint, abs(c.constant - mainTarget) > 0.5 {
            c.constant = mainTarget
        }
        if let c = dockStackWidthConstraint, abs(c.constant - dockTarget) > 0.5 {
            c.constant = dockTarget
        }
    }

    /// Updates constant width/height constraints for all mounted `layerHost` overlays from
    /// `bounds.size` so overlay subtrees never feed width/height forces back into `NSSplitView`.
    func updateLayerOverlayLayouts(forSize size: NSSize? = nil) {
        guard !layerOverlayLayouts.isEmpty else { return }
        let s = size ?? bounds.size
        let w = max(0, s.width)
        let h = max(0, s.height)

        func setIfChanged(_ c: NSLayoutConstraint, _ target: CGFloat) {
            if abs(c.constant - target) > 0.5 {
                c.constant = target
            }
        }

        for layout in layerOverlayLayouts {
            switch layout {
            case let .caret(lead, prefWidth, minWidth, maxWidth, maxHeight):
                let inset = composerContentLeadingInset(forWidth: w)
                let availW = max(1, min(620, w - inset - 14))
                setIfChanged(lead, inset)
                setIfChanged(maxWidth, availW)
                setIfChanged(prefWidth, min(560, availW))
                setIfChanged(minWidth, min(280, availW))
                let dockH = dockContainer.isHidden ? 0 : dockContainer.bounds.height
                let availAboveDock = dockH > 0 ? max(1, h - dockH - 14) : max(1, h * 0.48)
                setIfChanged(maxHeight, min(max(1, h * 0.48), availAboveDock))
            case let .screenPicker(width, height):
                setIfChanged(width, max(1, w))
                setIfChanged(height, max(1, h))
            case let .modalPicker(width, height, picker):
                var targetW: CGFloat
                var targetH: CGFloat
                if picker?.prefersLargeModal == true {
                    targetW = max(1, min(max(1, w - 24), max(w * 0.90, min(1140, max(1, w - 24))), 1240))
                    targetH = max(1, min(max(1, h - 24), max(h * 0.86, min(740, max(1, h - 24))), 860))
                } else {
                    targetW = max(1, min(max(1, w - 24), w * 0.86, 980))
                    targetH = max(1, min(max(1, h - 24), h * 0.80, 680))
                }
                // A list-only sheet (a hook's question, a small selector) is as tall as its rows.
                if let picker, let fit = picker.fittingHeight(forWidth: min(targetW, 680)) {
                    targetW = min(targetW, 680)
                    targetH = max(1, min(targetH, 540, fit))
                }
                setIfChanged(width, targetW)
                setIfChanged(height, targetH)
            case let .fullModal(width, height):
                setIfChanged(width, min(w, max(1, w - 32)))
                setIfChanged(height, min(h, max(1, h - 32)))
            case let .centeredModal(maxWidth, minWidth, maxHeight, isLarge):
                if isLarge {
                    let targetMaxW = max(1, min(780, w - 32, w * 0.90))
                    setIfChanged(maxWidth, targetMaxW)
                    setIfChanged(minWidth, min(720, targetMaxW))
                    setIfChanged(maxHeight, max(1, min(h - 32, h * 0.86)))
                } else {
                    let targetMaxW = max(1, w * 0.85)
                    setIfChanged(maxWidth, targetMaxW)
                    setIfChanged(minWidth, min(320, targetMaxW))
                    setIfChanged(maxHeight, max(1, h * 0.78))
                }
            }
        }
    }

    override func layout() {
        updateContentWidths()
        updateLayerOverlayLayouts()
        super.layout()
        if nativeEditorBox.superview != nil {
            updateNativeEditorHeightAndPlaceholder()
        }
        let narrow = isComposerNarrow
        if narrow != lastComposerNarrow {
            lastComposerNarrow = narrow
            invalidateDockForChromeUpdate()
        }
        if bounds.width > 0, bounds.height > 0, bounds.size != lastLayoutBoundsSize {
            lastLayoutBoundsSize = bounds.size
            if !isHidden, !isViewOccluded, !isRenderingMainLayout, !mainItemCache.isEmpty, !mainMountCheckScheduled {
                mainMountCheckScheduled = true
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.mainMountCheckScheduled = false
                    guard !self.isHidden, !self.isViewOccluded else { return }
                    if self.mainFollowsBottom, self.session.activeSurface?.drawsInline == true {
                        let clip = self.mainScrollView.contentView
                        if self.mainContentView.frame.height - (clip.bounds.origin.y + clip.bounds.height) > 1 {
                            self.scrollMainToBottom()
                        }
                    }
                    self.updateMainItemMounting(force: true)
                }
            }
        }
    }

    var isComposerNarrow: Bool {
        bounds.width > 0 && bounds.width < Self.narrowComposerThreshold
    }

    override func scrollWheel(with event: NSEvent) {
        clearHoverState()
        TspHoverRevealContainer.suppressForScroll()
        super.scrollWheel(with: event)
        if event.scrollingDeltaY > 0 { maybeRequestOlderHistory() }
        if isActivePaneProvider?() == true,
           let window,
           (window.firstResponder == nil || window.firstResponder === window) {
            restoreAppropriateFirstResponder()
        }
    }

    /// Screen-space caret rect for anchoring macOS IME popups on focused `editor`/`input` (§7.1).
    func focusedCaretScreenRect() -> NSRect? {
        guard !isHidden, let editor = focusedEditorView, let window else { return nil }
        let local = NSRect(x: 10, y: max(4, editor.bounds.height - 22), width: 2, height: 18)
        let windowRect = editor.convert(local, to: nil)
        return window.convertToScreen(windowRect)
    }

    /// Local `PgUp`/`PgDn` scrolling when focused inside dock `editor` (§7.1).
    func scrollMainPage(up: Bool) {
        let clip = mainScrollView.contentView
        let page = max(40, clip.bounds.height - 32)
        let currentY = clip.bounds.origin.y
        let maxY = max(0, mainContentView.frame.height - clip.bounds.height)
        let targetY = up ? max(0, currentY - page) : min(maxY, currentY + page)
        clip.scroll(to: NSPoint(x: 0, y: targetY))
        mainScrollView.reflectScrolledClipView(clip)
        if up { maybeRequestOlderHistory() }
    }

    /// Coalesce document mutations to at most one render + one `ack` per runloop tick (§6.1),
    /// pacing rapid `main`-only streaming frames so typing in `nativeEditorView` stays responsive.
    func scheduleRender() {
        guard !isApplyingLazyHeader else { return }
        if isViewOccluded {
            needsRenderWhenVisible = true
            return
        }
        let now = ProcessInfo.processInfo.systemUptime

        let delay: TimeInterval = {
            guard let surface = session.activeSurface,
                  !isHidden,
                  lastRenderedSurface === surface else {
                return 0
            }
            let doc = surface.document
            let interactiveChange = (lastFocusedId != doc.focusedId)
                || (lastPreeditText != preeditText)
                || (session.localFoldVersion != lastRenderedFoldVersion)
                || (doc.layerNode?.subtreeVersion ?? 0) != lastLayerSubtreeVersion
                || doc.pendingScroll != nil
                || doc.pendingReveal != nil
                || dockContainer.subviews.isEmpty
            if interactiveChange { return 0 }
            let dockDirty = (doc.dockNode?.subtreeVersion ?? 0) != lastDockSubtreeVersion
                || session.blobVersion != lastDockBlobVersion
            if dockDirty {
                // Allow structural dock changes immediately; editor-only echoes don't need to starve typing.
                if let dock = doc.dockNode,
                   let editorId = lastMountedDockEditorId,
                   dockStructuralSignature(dock: dock, in: doc, editorNodeId: editorId) != lastDockStructuralSignature {
                    return 0
                }
            }
            let isActivelyTyping = (now - lastUserTypingUptime) < 0.16
            let minInterval: TimeInterval = isActivelyTyping ? 0.10 : 0.045
            let elapsed = now - lastMainRenderUptime
            return elapsed < minInterval ? (minInterval - elapsed) : 0
        }()

        if renderScheduled {
            if delay == 0, let pending = pendingRenderWorkItem {
                pending.cancel()
                pendingRenderWorkItem = nil
                let work = DispatchWorkItem { [weak self] in
                    self?.pendingRenderWorkItem = nil
                    self?.renderNow()
                }
                pendingRenderWorkItem = work
                DispatchQueue.main.async(execute: work)
            }
            return
        }

        renderScheduled = true
        let work = DispatchWorkItem { [weak self] in
            self?.pendingRenderWorkItem = nil
            self?.renderNow()
        }
        pendingRenderWorkItem = work
        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    var isRenderScheduled: Bool { renderScheduled }

    var debugInspectionState: [String: Any] {
        let clip = mainScrollView.contentView
        let surface = session.activeSurface
        return [
            "active": surface != nil,
            "hidden": isHidden,
            "surface_id": surface?.id ?? NSNull(),
            "mode": surface?.mode.rawValue ?? NSNull(),
            "node_count": surface?.document.nodes.count ?? 0,
            "focused_id": surface?.document.focusedId ?? NSNull(),
            "render_scheduled": renderScheduled,
            "main_item_count": mainItemCache.count,
            "mounted_item_count": mainItemCache.values.filter { $0.slot.isContentAttached }.count,
            "scroll_y": Double(clip.bounds.origin.y),
            "viewport_height": Double(clip.bounds.height),
            "document_height": Double(mainContentView.frame.height),
            "using_native_editor": isUsingNativeEditor,
            "native_editor_text": isUsingNativeEditor ? nativeEditorView.string : "",
            "hover_active": TspHoverRevealContainer.currentHovered?.isDescendant(of: self) == true,
            "find_active": findState.isActive,
            "find_query": findState.query,
            "find_total": findHitCount,
            "find_selected": findSelectedIndex ?? NSNull(),
        ]
    }

    /// Programmatically scrolls the main TSP conversation viewport (used by `--control-socket` and tests).
    func scrollMain(
        dx: CGFloat = 0,
        dy: CGFloat = 0,
        toY: CGFloat? = nil,
        toTop: Bool = false,
        toBottom: Bool = false
    ) {
        layoutSubtreeIfNeeded()
        let clip = mainScrollView.contentView
        let maxY = max(0, mainContentView.frame.height - clip.bounds.height)
        let maxX = max(0, mainContentView.frame.width - clip.bounds.width)
        var targetX = clip.bounds.origin.x + dx
        var targetY: CGFloat
        if toTop {
            targetY = 0
        } else if toBottom {
            targetY = maxY
        } else if let toY {
            targetY = toY
        } else {
            targetY = clip.bounds.origin.y + dy
        }
        targetX = min(max(0, targetX), maxX)
        targetY = min(max(0, targetY), maxY)
        TspHoverRevealContainer.suppressForScroll()
        clip.scroll(to: NSPoint(x: targetX, y: targetY))
        mainScrollView.reflectScrolledClipView(clip)
        if toTop { maybeRequestOlderHistory() }
    }

    /// Re-renders composer metadata (session name / PR link) when terminal OSC 0 title or cwd updates.
    func refreshComposerMetadata() {
        guard session.activeSurface != nil else { return }
        let cwd = workingDirectoryProvider?() ?? ""
        let sessionName = sessionNameProvider?() ?? ""
        if lastRenderedComposerCwd == cwd && lastRenderedComposerSessionName == sessionName {
            return
        }
        lastDockSubtreeVersion = 0
        lastDockStructuralSignature = ""
        scheduleRender()
    }

    func handleAsyncDiagramRendered() {
        let wasNearBottom = (session.activeSurface?.drawsInline == true) && mainFollowsBottom
        let savedOrigin = mainScrollView.contentView.bounds.origin
        layoutSubtreeIfNeeded()
        if wasNearBottom {
            scrollMainToBottom()
        } else {
            let clip = mainScrollView.contentView
            let maxY = max(0, mainContentView.frame.height - clip.bounds.height)
            let clampedY = min(max(0, savedOrigin.y), maxY)
            if abs(clip.bounds.origin.y - clampedY) > 0.5 {
                clip.scroll(to: NSPoint(x: savedOrigin.x, y: clampedY))
                mainScrollView.reflectScrolledClipView(clip)
            }
        }
    }

    /// Computes a structural+version signature for `dock` that excludes editable text/cursor/decor/ghost
    /// changes on the mounted native editor node so keystrokes update the editor in-place without
    /// tearing down `dockContainer` or re-laying out long conversations.
    func dockStructuralSignature(
        dock: TspNode,
        in doc: TspDocument,
        editorNodeId: String?
    ) -> String {
        var parts: [String] = []
        func visit(_ node: TspNode) {
            if let editorNodeId, node.id == editorNodeId {
                let ro = node.props["readonly"]?.boolValue == true ? "1" : "0"
                let vim = node.props["mode"]?.stringValue != nil ? "1" : "0"
                parts.append("E:\(node.id):\(node.kind):\(node.isHidden ? 1 : 0):\(ro):\(vim):\(node.children.joined(separator: ","))")
            } else if dockTextUpdaters[node.id] != nil {
                let nonEmpty = !plainText(of: node).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "1" : "0"
                parts.append("T:\(node.id):\(node.kind):\(node.isHidden ? 1 : 0):\(nonEmpty):\(node.children.joined(separator: ","))")
            } else {
                parts.append("N:\(node.id):\(node.version):\(node.children.joined(separator: ","))")
            }
            for cid in node.children {
                if let child = doc.node(cid) {
                    visit(child)
                }
            }
        }
        visit(dock)
        return parts.joined(separator: "|")
    }

    /// Fast path: updates the mounted native dock editor in place when only its text/cursor/decor/ghost changed.
    /// Returns `(handled, heightChanged)`.
    func tryUpdateMountedDockEditorInPlace(
        surface: TspSurface,
        doc: TspDocument
    ) -> (handled: Bool, heightChanged: Bool) {
        guard isUsingNativeEditor,
              !dockContainer.subviews.isEmpty,
              nativeEditorBox.isDescendant(of: dockContainer),
              let editorId = lastMountedDockEditorId,
              let editorNode = doc.node(editorId),
              !editorNode.isHidden,
              editorNode.props["readonly"]?.boolValue != true,
              editorNode.props["mode"]?.stringValue == nil,
              session.supportsNativeEdit,
              let dock = doc.dockNode else {
            return (false, false)
        }
        let sig = dockStructuralSignature(dock: dock, in: doc, editorNodeId: editorId)
        guard sig == lastDockStructuralSignature else {
            return (false, false)
        }
        if !dockTextUpdaters.isEmpty {
            TspPalette.withSizeBump(0) {
                for (nodeId, updater) in dockTextUpdaters {
                    if let node = doc.node(nodeId) {
                        updater(node)
                    }
                }
            }
            dockContainer.layoutSubtreeIfNeeded()
        }
        let text = editorNode.props["text"]?.stringValue ?? ""
        let placeholder = composerPlaceholder(for: editorNode, surface: surface)
        let cursorUtf16 = max(0, min(text.utf16.count, editorNode.props["cursor"]?.intValue ?? text.utf16.count))
        let decor = TspEditorDecor.parse(editorNode.props["decor"])
        let ghost = editorNode.props["ghost"]?.textValue ?? ""
        let holdKeys = editorNode.props["hold"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let ownsNativeDictation = (eligibleNativeDictationEditor(in: doc, surface: surface)?.id == editorNode.id)
        if nativeEditorPlaceholder.stringValue != placeholder {
            nativeEditorPlaceholder.stringValue = placeholder
        }
        nativeEditorView.canNativeUndo = session.supportsNativeUndo
        nativeEditorView.nativeSpaceHoldEnabled = ownsNativeDictation
        nativeEditorView.syncFromProgram(
            surfaceId: surface.id,
            nodeId: editorNode.id,
            text: text,
            cursorUtf16: cursorUtf16,
            decor: decor,
            ghost: ghost,
            holdKeys: Self.filteredHoldKeys(holdKeys, strippingSpace: ownsNativeDictation),
            isDockComposer: true
        )
        if nativeDictationState.isActive && activeNativeDictationTarget() == nil {
            onNativeDictationTargetLost?()
        }
        let heightChanged = updateNativeEditorHeightAndPlaceholder()
        return (true, heightChanged)
    }

    func renderNow() {
        renderScheduled = false
        pendingRenderWorkItem?.cancel()
        pendingRenderWorkItem = nil
        guard !isApplyingLazyHeader else { return }
        needsRenderWhenVisible = false

        let preFirstResponder = window?.firstResponder
        let paneOwnedFocus = (preFirstResponder === nativeEditorView)
            || (preFirstResponder === superview?.subviews.first)
            || containsFirstResponder(in: window)
            || ((preFirstResponder == nil || preFirstResponder === window) && isActivePaneProvider?() == true)

        guard let surface = session.activeSurface else {
            let shouldRestoreTerminal = paneOwnedFocus
            let wasVisible = !isHidden
            isHidden = true
            if wasVisible {
                clearHoverState()
                onVisibilityChanged?(false)
            }
            isUsingNativeEditor = false
            nativeEditorView.nativeSpaceHoldEnabled = false
            if nativeDictationState.isActive {
                onNativeDictationTargetLost?()
            }
            lastRenderedSurface = nil
            lastRenderedSurfaceIdentity = nil
            lastMainSubtreeVersion = 0
            lastMainBlobVersion = 0
            lastMainDrawsInline = false
            lastMountPassClipHeight = nil
            cachedMainIsFullScreenPicker = false
            cachedMainHasLiveClockNodes = false
            mainVisibilityCache.removeAll()
            cachedMainToastIds.removeAll()
            findDidRender(mainChanged: true)
            lastRenderedComposerCwd = nil
            lastRenderedComposerSessionName = nil
            dismissActiveOptionMenu()
            resetDocAndTreeState()
            pickerViewCache.removeAll()
            tapeViewCache.removeAll()
            listViewCache.removeAll()
            layerOverlayLayouts.removeAll()
            dockLiveClockUpdaters.removeAll()
            dockTextUpdaters.removeAll()
            mainLiveClockUpdaters.removeAll()
            agentUi.resetTrayState(preserveFocusCounter: false)
            nativeEditorView.resetForNewSurface()
            stopClockTimer()
            focusedEditorView = nil
            if shouldRestoreTerminal {
                onRequestTerminalFirstResponder?()
            }
            return
        }

        let wasHidden = isHidden
        isHidden = false
        if wasHidden {
            onVisibilityChanged?(true)
        }
        for sync in docLiveDraftSyncByNodeId.values { sync() }
        let doc = surface.document
        let sans = surface.font == "sans"
        let previousSurfaceIdentity = lastRenderedSurfaceIdentity
        let surfaceChanged = lastRenderedSurface !== surface

        if surfaceChanged {
            let sameSurfaceInstanceResync = previousSurfaceIdentity != nil
                && previousSurfaceIdentity?.id == surface.id
                && previousSurfaceIdentity?.incarnation == surface.incarnation
                && previousSurfaceIdentity?.drawsInline == true
                && surface.drawsInline
            let sameOmpSessionReload = previousSurfaceIdentity != nil
                && previousSurfaceIdentity?.drawsInline == true
                && surface.drawsInline
                && previousSurfaceIdentity?.role == "omp.session"
                && surface.role == "omp.session"
            let preserveDockDraft = (sameSurfaceInstanceResync || sameOmpSessionReload)
                && lastMountedDockEditorId != nil
                && nativeEditorView.activeNodeId == lastMountedDockEditorId
                && !nativeEditorView.string.isEmpty

            lastRenderedSurface = surface
            lastRenderedSurfaceIdentity = RenderedSurfaceIdentity(
                id: surface.id,
                incarnation: surface.incarnation,
                role: surface.role,
                drawsInline: surface.drawsInline
            )
            dismissActiveOptionMenu()
            resetDocAndTreeState()
            mainItemOrder.removeAll()
            mainItemCache.removeAll()
            pickerViewCache.removeAll()
            tapeViewCache.removeAll()
            listViewCache.removeAll()
            layerOverlayLayouts.removeAll()
            agentUi.resetTrayState(preserveFocusCounter: false)
            if preserveDockDraft {
                nativeEditorView.prepareForSurfaceReload(sameSurface: sameSurfaceInstanceResync)
            } else {
                nativeEditorView.resetForNewSurface()
            }
            mainStack.arrangedSubviews.forEach {
                mainStack.removeArrangedSubview($0)
                $0.removeFromSuperview()
            }
            lastMainSubtreeVersion = 0
            lastMainBlobVersion = 0
            lastMainDrawsInline = false
            lastMountPassClipHeight = nil
            cachedMainIsFullScreenPicker = false
            cachedMainHasLiveClockNodes = false
            mainVisibilityCache.removeAll()
            cachedMainToastIds.removeAll()
            lastDockSubtreeVersion = 0
            lastDockStructuralSignature = ""
            lastDockNativeDictationEditorId = nil
            lastMountedDockEditorId = nil
            dockLiveClockUpdaters.removeAll()
            dockTextUpdaters.removeAll()
            mainLiveClockUpdaters.removeAll()
            lastLayerSubtreeVersion = 0
            if !surface.drawsInline {
                isUsingNativeEditor = false
            }
        }

        let savedScrollOrigin = mainScrollView.contentView.bounds.origin
        let foldChanged = (session.localFoldVersion != lastRenderedFoldVersion)
        lastRenderedFoldVersion = session.localFoldVersion
        let mainVer = doc.mainNode?.subtreeVersion ?? 0
        var mainEditorFocusChanged = false
        if lastFocusedId != doc.focusedId {
            for fid in [lastFocusedId, doc.focusedId].compactMap({ keyboardEditorId(forFocus: $0, in: doc) }) {
                if let rootId = mainRootChildId(ofEditor: fid, in: doc) {
                    mainItemCache.removeValue(forKey: rootId)
                    mainEditorFocusChanged = true
                }
            }
        }
        let mainDirty = surfaceChanged
            || mainVer != lastMainSubtreeVersion
            || surface.drawsInline != lastMainDrawsInline
            || foldChanged
            || session.blobVersion != lastMainBlobVersion
            || mainEditorFocusChanged
        let isFullScreenPicker: Bool
        if mainDirty {
            isFullScreenPicker = singleScreenPickerNode(in: doc, surface: surface) != nil
            cachedMainIsFullScreenPicker = isFullScreenPicker
        } else {
            isFullScreenPicker = cachedMainIsFullScreenPicker
        }
        mainStack.edgeInsets = isFullScreenPicker
            ? NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
            : NSEdgeInsets(top: 6, left: 8, bottom: 10, right: 8)
        let wasNearBottom = surface.drawsInline && mainFollowsBottom
        hasLiveClockNodes = false
        mainHasLiveClockNodes = false
        let dockVer = doc.dockNode?.subtreeVersion ?? 0
        let focusChanged = lastFocusedId != doc.focusedId || lastPreeditText != preeditText
        let currentActiveAsk = activeAskNode(in: doc)
        let currentActiveAskId = currentActiveAsk?.id
        let activeAskChanged = (currentActiveAskId != lastActiveAskNodeId)
        lastActiveAskNodeId = currentActiveAskId
        if currentActiveAsk == nil {
            lastAutoFocusedAskNodeId = nil
        }
        let currentNativeDictationEditorId = eligibleNativeDictationEditor(in: doc, surface: surface)?.id
        let nativeDictationOwnershipChanged = (currentNativeDictationEditorId != lastDockNativeDictationEditorId)
        let dockDirty = surfaceChanged
            || dockVer != lastDockSubtreeVersion
            || session.blobVersion != lastDockBlobVersion
            || focusChanged
            || activeAskChanged
            || nativeDictationOwnershipChanged
            || dockContainer.subviews.isEmpty
            || nativeEditorView.needsProgramResync
        var willRebuildDock = dockDirty
        var dockChanged = false

        if dockDirty && !surfaceChanged && !focusChanged && !activeAskChanged && !nativeDictationOwnershipChanged && session.blobVersion == lastDockBlobVersion {
            let inPlace = tryUpdateMountedDockEditorInPlace(surface: surface, doc: doc)
            if inPlace.handled {
                willRebuildDock = false
                dockChanged = inPlace.heightChanged
                lastDockSubtreeVersion = dockVer
                if dockHasLiveClockNodes {
                    hasLiveClockNodes = true
                }
            }
        } else if !dockDirty && dockHasLiveClockNodes {
            hasLiveClockNodes = true
        }

        if willRebuildDock {
            dockHasLiveClockNodes = false
            lastDockBlobVersion = session.blobVersion
            lastDockNativeDictationEditorId = currentNativeDictationEditorId
            lastNativeDictationMicStyle = nil
            lastNativeDictationDownloadPercent = nil
            focusedEditorView = nil
            focusedCaretUpdater = nil
        }

        let layerVer = doc.layerNode?.subtreeVersion ?? 0
        let willRebuildLayer = surfaceChanged || layerVer != lastLayerSubtreeVersion || focusChanged

        // 1. Reconcile `main` region incrementally by top-level child `subtreeVersion`.
        let previousFirstID = mainItemOrder.first
        var scrollAnchor: (id: String, offset: CGFloat)?
        if mainDirty, surface.chat && !surfaceChanged && !wasNearBottom,
           doc.pendingScroll == nil, doc.pendingReveal == nil,
           let previousFirstID, doc.mainChildIDs.first != previousFirstID {
            for (id, slot) in zip(mainItemOrder, mainStack.arrangedSubviews) {
                let frame = mainStack.convert(slot.frame, to: mainContentView)
                if frame.maxY > savedScrollOrigin.y {
                    scrollAnchor = (id, frame.minY - savedScrollOrigin.y)
                    break
                }
            }
        }
        let mainChanged: Bool
        if mainDirty {
            mainChanged = reconcileMain(surface: surface, doc: doc, sans: sans, isFullScreenPicker: isFullScreenPicker)
            lastMainSubtreeVersion = mainVer
            lastMainBlobVersion = session.blobVersion
            lastMainDrawsInline = surface.drawsInline
            cachedMainHasLiveClockNodes = mainHasLiveClockNodes
            if mainChanged {
                lastMainRenderUptime = ProcessInfo.processInfo.systemUptime
            }
        } else {
            mainChanged = false
            mainHasLiveClockNodes = cachedMainHasLiveClockNodes
            if mainHasLiveClockNodes {
                hasLiveClockNodes = true
            }
        }

        // Keep any active push-to-talk hold alive while the dock transiently detaches and re-mounts the native editor.
        let reparentingNativeEditor = willRebuildDock && nativeEditorBox.superview != nil
        if reparentingNativeEditor {
            nativeEditorView.isReparenting = true
        }
        defer {
            if reparentingNativeEditor {
                nativeEditorView.isReparenting = false
                if nativeEditorView.window == nil || (window != nil && window?.firstResponder !== nativeEditorView) {
                    nativeEditorView.releaseActiveHold()
                }
            }
        }

        // 2. Rebuild `dock` only when structural/non-editor nodes changed, focus/preedit changed, or blobs updated.
        if willRebuildDock {
            rebuildDock(surface: surface, doc: doc, sans: sans)
            lastDockSubtreeVersion = dockVer
            dockChanged = true
        }

        // 3. Rebuild `layer` overlays when dirty.
        var layerChanged = false
        if willRebuildLayer {
            layerChanged = rebuildLayer(surface: surface, doc: doc, sans: sans)
            lastLayerSubtreeVersion = layerVer
        }
        // Floating toasts sit bottom-centered over the transcript, above the dock.
        reconcileToasts(surface: surface, doc: doc, sans: sans, mainDirty: mainDirty)

        lastFocusedId = doc.focusedId
        lastPreeditText = preeditText
        let consumedTransients = doc.pendingScroll != nil || doc.pendingReveal != nil
        let needsLayoutPass = mainChanged || dockChanged || layerChanged || surfaceChanged || consumedTransients

        do {
            isRenderingMainLayout = true
            defer { isRenderingMainLayout = false }

            if needsLayoutPass {
                if !mainChanged && !layerChanged && !surfaceChanged && !consumedTransients && dockChanged {
                    let prevDockHeight = dockContainer.frame.height
                    dockContainer.layoutSubtreeIfNeeded()
                    var editorHeightChanged = false
                    if nativeEditorBox.superview != nil {
                        editorHeightChanged = updateNativeEditorHeightAndPlaceholder()
                    }
                    if editorHeightChanged || abs(dockContainer.frame.height - prevDockHeight) > 0.5 || needsLayout {
                        layoutSubtreeIfNeeded()
                        if editorHeightChanged, let scroll = askScrollView, nativeEditorBox.isDescendant(of: scroll) {
                            nativeEditorBox.scrollToVisible(nativeEditorBox.bounds.insetBy(dx: 0, dy: -8))
                        }
                    }
                } else {
                    layoutSubtreeIfNeeded()
                    var editorHeightChanged = false
                    if nativeEditorBox.superview != nil {
                        editorHeightChanged = updateNativeEditorHeightAndPlaceholder()
                    }
                    // Second pass only when layout still needs settling (e.g. newly wrapped NSTextField or editor height change).
                    if editorHeightChanged || surfaceChanged || dockChanged || layerChanged || mainContentView.needsLayout || mainStack.needsLayout {
                        layoutSubtreeIfNeeded()
                    }
                }
            }

            // 4. Honor `reveal`, `scroll`, or sticky-bottom scrolling (inline chat only; screen surfaces start at top).
            if let pendingScroll = doc.pendingScroll {
                doc.pendingScroll = nil
                applyScrollAmount(pendingScroll.amount)
                let clip = mainScrollView.contentView
                mainFollowsBottom = mainContentView.frame.height - (clip.bounds.origin.y + clip.bounds.height) <= 1
            } else if let pendingReveal = doc.pendingReveal {
                doc.pendingReveal = nil
                if let targetView = mainItemCache[pendingReveal.id]?.view {
                    attachMainItem(id: pendingReveal.id)
                    mainContentView.allowProgrammaticScrollToVisible = true
                    defer { mainContentView.allowProgrammaticScrollToVisible = false }
                    targetView.scrollToVisible(targetView.bounds)
                }
                let clip = mainScrollView.contentView
                mainFollowsBottom = mainContentView.frame.height - (clip.bounds.origin.y + clip.bounds.height) <= 1
            } else if surfaceChanged {
                if surface.drawsInline { scrollMainToBottom() } else { scrollMainToTop() }
            } else if needsLayoutPass && wasNearBottom && !foldChanged {
                scrollMainToBottom()
            } else if needsLayoutPass {
                let targetY: CGFloat?
                if let scrollAnchor, let previousFirstID, mainItemOrder.first != previousFirstID,
                   mainItemCache[previousFirstID] != nil, let slot = mainItemCache[scrollAnchor.id]?.slot {
                    targetY = mainStack.convert(slot.frame, to: mainContentView).minY - scrollAnchor.offset
                } else {
                    targetY = surface.drawsInline ? savedScrollOrigin.y : nil
                }
                if let targetY {
                    let clip = mainScrollView.contentView
                    let maxY = max(0, mainContentView.frame.height - clip.bounds.height)
                    let clampedY = min(max(0, targetY), maxY)
                    if abs(clip.bounds.origin.y - clampedY) > 0.5 {
                        clip.scroll(to: NSPoint(x: savedScrollOrigin.x, y: clampedY))
                        mainScrollView.reflectScrolledClipView(clip)
                    }
                    mainFollowsBottom = mainContentView.frame.height - (clip.bounds.origin.y + clip.bounds.height) <= 1
                }
            }
        }
        if mainChanged || surfaceChanged || consumedTransients {
            updateMainItemMounting(force: true)
        } else if needsLayoutPass {
            updateMainItemMounting(force: false)
        }

        if !nativeEditorBox.isDescendant(of: self) {
            nativeEditorBox.removeFromSuperview()
            isUsingNativeEditor = false
        }

        // 5. Preserve / route keyboard focus reliably across startup, dock rebuilds, pickers, and modals.
        if let askNode = currentActiveAsk {
            let focusInsideAsk = doc.focusedId == askNode.id
                || doc.focusedId.map { doc.isDescendant($0, of: askNode.id) } == true
            if focusInsideAsk {
                lastAutoFocusedAskNodeId = askNode.id
            } else if lastAutoFocusedAskNodeId != askNode.id {
                lastAutoFocusedAskNodeId = askNode.id
                session.sendFocus(surfaceId: surface.id, nodeId: askNode.id)
            }
        }
        let modalOverlayActive = session.hasModalLayerOverlay
        let nativeEditorDisabledForAsk = isNativeEditorDisabledForAsk(in: doc)
        let focusMovedOffNativeEditor: Bool = {
            guard let fid = doc.focusedId, doc.node(fid) != nil else { return false }
            guard let activeId = nativeEditorView.activeNodeId else { return false }
            return keyboardEditorId(forFocus: fid, in: doc) != activeId
        }()
        let userActivelyEditingInline = !modalOverlayActive
            && !nativeEditorDisabledForAsk
            && !focusMovedOffNativeEditor
            && surface.drawsInline
            && nativeEditorBox.superview != nil
            && (preFirstResponder === nativeEditorView || window?.firstResponder === nativeEditorView)
        if userActivelyEditingInline && !isUsingNativeEditor {
            isUsingNativeEditor = true
        }
        let keepingDocEditorFocus = (!docEditingNodeIds.isEmpty || !docCommentingByNodeId.isEmpty)
            && !surfaceChanged
            && containsFirstResponder(in: window)
        // Until an in-place screen surface's first node lands, input already goes to it, not the drawn inline surface.
        if keepingDocEditorFocus {
            // Preserve keyboard focus inside active inline `doc` / comment editors across rebuilds.
        } else if modalOverlayActive || !surface.drawsInline || !isUsingNativeEditor || surface !== session.inputSurface {
            if paneOwnedFocus || window?.firstResponder === nativeEditorView {
                onRequestTerminalFirstResponder?()
            }
        } else if isUsingNativeEditor, paneOwnedFocus {
            let keepingTextSelection = isOurSelectionFieldEditor(preFirstResponder) != nil
                && !surfaceChanged && !focusChanged && !willRebuildDock
            if !keepingTextSelection && (willRebuildDock || surfaceChanged || focusChanged || window?.firstResponder !== nativeEditorView) {
                _ = focusNativeEditorIfEligible()
            }
        }

        let caretOverlayActive = session.hasCaretAnchoredOverlay
        if agentUi.trayPendingFocusHandoff {
            agentUi.trayPendingFocusHandoff = false
            let handoffOK = paneOwnedFocus
                && !modalOverlayActive
                && !caretOverlayActive
                && surface.drawsInline
                && surface === session.inputSurface
                && nativeEditorBox.superview != nil
                && focusNativeEditorIfEligible()
                && window?.firstResponder === nativeEditorView
            if handoffOK, let focusedRef = agentUi.trayFocusedRef {
                agentUi.trayModeActive = true
                updateTrayCardHighlights()
                scrollTrayCardIntoView(ref: focusedRef)
            } else {
                agentUi.trayModeActive = false
                updateTrayCardHighlights()
            }
        } else if agentUi.trayModeActive && (
            modalOverlayActive
            || caretOverlayActive
            || surface !== session.inputSurface
            || !surface.drawsInline
            || !isUsingNativeEditor
            || nativeEditorBox.superview == nil
            || window?.firstResponder !== nativeEditorView
        ) {
            agentUi.trayModeActive = false
            updateTrayCardHighlights()
        }

        if nativeDictationState.isActive {
            let liveTarget = activeNativeDictationTarget()
            if liveTarget == nil
                || liveTarget?.surfaceId != nativeEditorView.activeSurfaceId
                || liveTarget?.editorNodeId != nativeEditorView.activeNodeId {
                onNativeDictationTargetLost?()
            }
        }

        // 6. Manage live clock timer (spinners, elapsed ages, fallback caret blink).
        updateClockTimer(needed: hasLiveClockNodes || dockHasLiveClockNodes || (!isUsingNativeEditor && doc.focusedId != nil))
        if findState.isActive {
            findDidRender(mainChanged: mainChanged || surfaceChanged)
        }
        // 7. Emit resize + single coalesced frame `ack` (§6.1).
        if let geom = geometryProvider?() {
            session.didDrawFrame(
                cols: geom.cols, cellW: geom.cellW, cellH: geom.cellH,
                consumedTransients: consumedTransients
            )
        } else {
            session.didDrawFrame(consumedTransients: consumedTransients)
        }
        maybeRequestOlderHistory()
    }

    func handleTspWindowUpdated() {
        findWindowDidUpdate()
        // A queued render will first restore the viewport against the newly prepended slots.
        if !isRenderScheduled { maybeRequestOlderHistory() }
    }

    private func maybeRequestOlderHistory() {
        guard !isViewOccluded, !isApplyingLazyHeader, !isRenderingMainLayout,
              !findState.pendingStepBackToRemote,
              let surface = session.activeSurface, surface.chat,
              surface.olderHistoryCount > 0, !surface.isLoadingOlderHistory else { return }
        let bounds = mainScrollView.contentView.bounds
        guard bounds.minY <= max(bounds.height, 200) else { return }
        session.requestLoadOlderHistory()
    }

    func scrollMainToTop() {
        let clip = mainScrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: 0))
        mainScrollView.reflectScrolledClipView(clip)
        maybeRequestOlderHistory()
    }
    /// Re-derives `mainFollowsBottom` only when the clip origin moved; viewport resizes (dock growth)
    /// and content growth keep the current pin.
    func mainClipBoundsDidChange() {
        let clip = mainScrollView.contentView
        let y = clip.bounds.origin.y
        defer { maybeRequestOlderHistory() }
        guard abs(y - lastObservedMainClipOriginY) > 0.01 else { return }
        lastObservedMainClipOriginY = y
        guard !isRenderingMainLayout else { return }
        mainFollowsBottom = mainContentView.frame.height - (y + clip.bounds.height) <= 1
        updateMainItemMounting(force: false)
    }

    /// Attaches `main` items within 1.5 viewports of the visible rect and detaches those more than 3
    /// viewports away (the gap keeps small scrolls from churning). Attaching can change an item's
    /// height (its spacer kept a stale one across width changes or async content), so the first
    /// visible item stays put on screen, or the bottom pin holds.
    func updateMainItemMounting(force: Bool) {
        guard !isUpdatingMainItemMounting else { return }
        let initialClip = mainScrollView.contentView.bounds
        guard initialClip.height > 0 else { return }
        let clipGrew = lastMountPassClipHeight.map { initialClip.height > $0 + 0.5 } ?? true
        if !force, !clipGrew, let last = lastMountPassClipY, abs(initialClip.minY - last) < initialClip.height / 2 { return }
        let slots = mainStack.arrangedSubviews.compactMap { $0 as? TspMainItemSlot }
        guard !slots.isEmpty else { return }
        isUpdatingMainItemMounting = true
        defer { isUpdatingMainItemMounting = false }

        let keepAll = mainIsFullScreenPicker
        let responder = window?.firstResponder as? NSView

        // Attach items near the viewport first and re-check if re-anchoring/bottom-pinning moved
        // the clip into a region that still has detached slots.
        for _ in 0..<4 {
            let clip = mainScrollView.contentView.bounds
            guard clip.height > 0 else { break }
            let attachMargin = clip.height * 1.5
            let attachRange = (clip.minY - attachMargin)...(clip.maxY + attachMargin)
            var toAttach: [TspMainItemSlot] = []
            for slot in slots {
                let frame = mainStack.convert(slot.frame, to: mainContentView)
                let span = frame.minY...max(frame.minY, frame.maxY)
                if (keepAll || span.overlaps(attachRange)), !slot.isContentAttached {
                    toAttach.append(slot)
                }
            }
            if toAttach.isEmpty { break }
            withMainScrollAnchor(slots: slots) {
                toAttach.forEach { $0.attachContent() }
            }
        }

        // Detach only once the viewport has settled so far-off slots never take a mid-reanchor frame.
        let settledClip = mainScrollView.contentView.bounds
        lastMountPassClipY = settledClip.minY
        lastMountPassClipHeight = settledClip.height
        guard !keepAll, settledClip.height > 0 else { return }
        let keepMargin = settledClip.height * 3.0
        let keepRange = (settledClip.minY - keepMargin)...(settledClip.maxY + keepMargin)
        for slot in slots where slot.isContentAttached {
            let frame = mainStack.convert(slot.frame, to: mainContentView)
            let span = frame.minY...max(frame.minY, frame.maxY)
            if !span.overlaps(keepRange),
               !(responder.map { $0.isDescendant(of: slot.content) } ?? false) {
                slot.detachContent()
            }
        }
    }

    /// Attaches the `main` item `id` (find and reveal need its laid-out views).
    func attachMainItem(id: String) {
        guard let slot = mainItemCache[id]?.slot, !slot.isContentAttached else { return }
        let slots = mainStack.arrangedSubviews.compactMap { $0 as? TspMainItemSlot }
        isUpdatingMainItemMounting = true
        defer { isUpdatingMainItemMounting = false }
        withMainScrollAnchor(slots: slots) { slot.attachContent() }
    }

    /// Runs `mutate`, lays `main` out, then restores the first visible slot's on-screen offset (or the
    /// bottom pin) so height changes above the viewport never move what the user is reading.
    private func withMainScrollAnchor(slots: [TspMainItemSlot], _ mutate: () -> Void) {
        let clipView = mainScrollView.contentView
        let top = clipView.bounds.minY
        func docMinY(_ slot: TspMainItemSlot) -> CGFloat {
            mainStack.convert(slot.frame, to: mainContentView).minY
        }
        let anchor = slots.first { mainStack.convert($0.frame, to: mainContentView).maxY > top }
        let offset = anchor.map { docMinY($0) - top }
        let followsBottom = mainFollowsBottom
        let prevRendering = isRenderingMainLayout
        isRenderingMainLayout = true
        defer { isRenderingMainLayout = prevRendering }
        mutate()
        mainScrollView.layoutSubtreeIfNeeded()
        if mainContentView.needsLayout || mainStack.needsLayout {
            mainScrollView.layoutSubtreeIfNeeded()
        }
        if followsBottom, session.activeSurface?.drawsInline == true {
            scrollMainToBottom()
        } else if let anchor, let offset {
            let maxY = max(0, mainContentView.frame.height - clipView.bounds.height)
            let y = min(max(0, docMinY(anchor) - offset), maxY)
            if abs(y - clipView.bounds.minY) > 0.5 {
                clipView.scroll(to: NSPoint(x: clipView.bounds.minX, y: y))
                mainScrollView.reflectScrolledClipView(clipView)
            }
        }
        lastMountPassClipY = clipView.bounds.minY
    }

    func scrollMainToBottom() {
        let clip = mainScrollView.contentView
        let maxY = max(0, mainContentView.frame.height - clip.bounds.height)
        clip.scroll(to: NSPoint(x: 0, y: maxY))
        mainScrollView.reflectScrolledClipView(clip)
        mainFollowsBottom = true
    }

    func applyScrollAmount(_ amount: String) {
        let clip = mainScrollView.contentView
        let currentY = clip.bounds.origin.y
        let maxY = max(0, mainContentView.frame.height - clip.bounds.height)
        let targetY: CGFloat
        switch amount {
        case "line-up": targetY = max(0, currentY - 24)
        case "line-down": targetY = min(maxY, currentY + 24)
        case "page-up": targetY = max(0, currentY - max(40, clip.bounds.height - 32))
        case "page-down": targetY = min(maxY, currentY + max(40, clip.bounds.height - 32))
        case "start": targetY = 0
        case "end": targetY = maxY
        default: return
        }
        clip.scroll(to: NSPoint(x: 0, y: targetY))
        mainScrollView.reflectScrolledClipView(clip)
    }

    func updateClockTimer(needed: Bool) {
        if isViewOccluded {
            stopClockTimer()
            return
        }
        if needed && clockTimer == nil {
            // 80ms tick (~12.5fps) gives smooth 0.1s decimal progression without skipping tenths.
            clockTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.isHidden, !self.isHiddenOrHasHiddenAncestor, !self.isViewOccluded else { return }

                    self.clockPhase &+= 1
                    if self.clockPhase % 6 == 0 {
                        self.caretVisible.toggle()
                        self.focusedCaretUpdater?(self.caretVisible)
                    }
                    let nowMs = ProcessInfo.processInfo.systemUptime * 1000
                    if self.dockHasLiveClockNodes && !self.dockLiveClockUpdaters.isEmpty {
                        TspPalette.withSizeBump(0) {
                            for updater in self.dockLiveClockUpdaters {
                                updater(self.clockPhase, nowMs)
                            }
                        }
                    } else if self.dockHasLiveClockNodes {
                        self.lastDockSubtreeVersion = 0
                        self.lastDockStructuralSignature = ""
                        self.scheduleRender()
                    }
                    // Transcript clocks wait out a live scroll (each tick re-lays out the stack under the
                    // moving content) and skip items detached far from the viewport.
                    if self.mainHasLiveClockNodes && !self.isMainLiveScrolling {
                        let hasMainUpdaters = self.mainLiveClockUpdaters.values.contains { !$0.isEmpty }
                        if hasMainUpdaters {
                            for (rootId, updaters) in self.mainLiveClockUpdaters
                            where self.mainItemCache[rootId]?.slot.isContentAttached != false {
                                for updater in updaters {
                                    updater(self.clockPhase, nowMs)
                                }
                            }
                        } else {
                            self.scheduleRender()
                        }
                    }
                }
            }
        } else if !needed {
            stopClockTimer()
        }
    }

    func stopClockTimer() {
        clockTimer?.invalidate()
        clockTimer = nil
    }

    // MARK: - Native Dictation Ownership & In-Place UI Updates

    static func filteredHoldKeys(_ holdKeys: [String], strippingSpace: Bool) -> [String] {
        guard strippingSpace else { return holdKeys }
        return holdKeys.filter { $0.lowercased() != "space" }
    }

    func eligibleNativeDictationEditor(in doc: TspDocument, surface: TspSurface) -> TspNode? {
        guard nativeDictationEnabled,
              session.supportsNativeEdit,
              surface.drawsInline,
              surface === session.inputSurface,
              !session.hasModalLayerOverlay,
              activeAskNode(in: doc) == nil,
              let dock = doc.dockNode else {
            return nil
        }
        guard let composerLine = findDescendant(in: doc, root: dock, matching: {
            $0.role == "omp.composer.line" && !$0.isHidden
        }) else {
            return nil
        }
        guard let editor = findDescendant(in: doc, root: composerLine, matching: {
            ($0.kind == "editor" || $0.kind == "input")
                && !$0.isHidden
                && $0.props["readonly"]?.boolValue != true
                && $0.props["mode"]?.stringValue == nil
        }) else {
            return nil
        }
        let typingEditorId = keyboardEditorId(forFocus: doc.focusedId, in: doc)
        if let fid = typingEditorId, fid != editor.id, let focused = doc.node(fid) {
            if focused.props["readonly"]?.boolValue != true && focused.props["mode"]?.stringValue == nil {
                return nil
            }
        }
        return editor
    }

    /// True when an active TSP surface or modal overlay owns input for this pane,
    /// so raw PTY dictation must not start or continue pasting into the underlying terminal.
    var blocksRawPaneDictation: Bool {
        !isHidden && (session.activeSurface != nil || session.inputSurface != nil || session.hasModalLayerOverlay)
    }

    func activeNativeDictationTarget() -> (surfaceId: String, surfaceIncarnation: UInt64, editorNodeId: String)? {
        guard !isHidden,
              isUsingNativeEditor,
              let surface = session.activeSurface,
              let editor = eligibleNativeDictationEditor(in: surface.document, surface: surface),
              nativeEditorView.activeNodeId == editor.id else {
            return nil
        }
        return (surface.id, surface.incarnation, editor.id)
    }

    func applyNativeDictationState(_ state: TspDictationUiState) {
        nativeDictationState = state
        syncNativeDictationMicButton(state)
        syncNativeDictationFooterSlot(state)
        updateNativeDictationClockTimer()
    }

    func syncNativeDictationMicButton(_ state: TspDictationUiState) {
        guard let box = nativeDictationMicBox, let iconView = nativeDictationMicIcon else { return }
        let styleKey: MicButtonStyleKey
        let symbolName: String
        let restBg: NSColor
        let restTint: NSColor
        let borderColor: NSColor
        let tip: String

        switch state {
        case .recording, .finalizing:
            styleKey = .recording
            symbolName = "mic.fill"
            restBg = TspPalette.error.withAlphaComponent(0.14)
            restTint = TspPalette.error
            borderColor = TspPalette.error.withAlphaComponent(0.40)
            tip = "Stop dictation"
        case .downloading:
            styleKey = .busy
            symbolName = "mic"
            restBg = TspPalette.editorBg
            restTint = TspPalette.dim
            borderColor = .clear
            tip = "Cancel download"
        case .error(let msg):
            styleKey = .error(msg)
            symbolName = "mic"
            restBg = TspPalette.error.withAlphaComponent(0.10)
            restTint = TspPalette.error
            borderColor = TspPalette.error.withAlphaComponent(0.32)
            tip = msg
        case .idle, .starting:
            styleKey = .idle
            symbolName = "mic"
            restBg = TspPalette.editorBg
            restTint = TspPalette.footerFg
            borderColor = .clear
            tip = "Start dictation (hold , or ⌘⇧.)"
        }

        guard lastNativeDictationMicStyle != styleKey || iconView.image == nil else { return }
        lastNativeDictationMicStyle = styleKey

        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Speech to text") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
            iconView.image = img.withSymbolConfiguration(cfg) ?? img
        }
        iconView.contentTintColor = restTint
        box.layer?.backgroundColor = restBg.cgColor
        box.layer?.borderWidth = borderColor == .clear ? 0 : 1
        box.layer?.borderColor = borderColor.cgColor
        box.toolTip = tip
    }

    func syncNativeDictationFooterSlot(_ state: TspDictationUiState) {
        guard let slot = nativeDictationFooterSlot else { return }

        // Fast path: already recording and only audio level / partial changed.
        if case .recording(let level, let startedAt, _) = state,
           !slot.isHidden,
           let wave = nativeDictationWaveView,
           let clock = nativeDictationClockLabel {
            wave.level = level
            updateNativeDictationClockLabel(clock, startedAtUptime: startedAt)
            return
        }

        // Keep the previous red recording display in place while finalizing (no flash).
        if case .finalizing = state {
            nativeDictationWaveView?.level = 0
            return
        }

        // Fast path: downloading percentage unchanged — avoid rebuilding pill on every chunk.
        if case .downloading(let progress) = state {
            let pct = Int((max(0, min(1, progress)) * 100).rounded())
            if !slot.isHidden, lastNativeDictationDownloadPercent == pct {
                return
            }
            lastNativeDictationDownloadPercent = pct
        } else {
            lastNativeDictationDownloadPercent = nil
        }

        slot.subviews.forEach { $0.removeFromSuperview() }
        nativeDictationWaveView = nil
        nativeDictationClockLabel = nil

        switch state {
        case .idle, .starting:
            if !slot.isHidden {
                slot.isHidden = true
                nativeDictationBarRow?.invalidateNaturalWidth(of: slot)
            }
            return
        default:
            break
        }

        let pill = buildNativeComposerDictationPill(for: state, sans: nativeDictationSans)
        slot.addSubview(pill)
        NSLayoutConstraint.activate([
            pill.leadingAnchor.constraint(equalTo: slot.leadingAnchor),
            pill.trailingAnchor.constraint(equalTo: slot.trailingAnchor),
            pill.topAnchor.constraint(equalTo: slot.topAnchor),
            pill.bottomAnchor.constraint(equalTo: slot.bottomAnchor),
        ])
        slot.isHidden = false
        nativeDictationBarRow?.invalidateNaturalWidth(of: slot)
    }

    func updateNativeDictationClockLabel(_ label: NSTextField, startedAtUptime: TimeInterval) {
        let elapsedMs = max(0, (ProcessInfo.processInfo.systemUptime - startedAtUptime) * 1000.0)
        let text = TspTextFormatter.formatDuration(elapsedMs, clock: true)
        if label.stringValue != text {
            let clockFont = TspPalette.withSizeBump(0) {
                TspPalette.bodyFont(sans: nativeDictationSans, size: Self.composerFooterFontSize)
            }
            label.attributedStringValue = NSAttributedString(string: text, attributes: [
                .font: clockFont,
                .foregroundColor: TspPalette.error,
            ])
        }
    }

    private func updateNativeDictationClockTimer() {
        if case .recording = nativeDictationState, !isViewOccluded {
            guard nativeDictationClockTimer == nil else { return }
            let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self,
                          case .recording(_, let startedAt, _) = self.nativeDictationState,
                          let clock = self.nativeDictationClockLabel else { return }
                    self.updateNativeDictationClockLabel(clock, startedAtUptime: startedAt)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            nativeDictationClockTimer = timer
        } else {
            stopNativeDictationClockTimer()
        }
    }

    private func stopNativeDictationClockTimer() {
        nativeDictationClockTimer?.invalidate()
        nativeDictationClockTimer = nil
    }

    // MARK: - Region Builders

    static func isIntrinsicWidthLeaf(_ node: TspNode) -> Bool {
        switch node.kind {
        case "image", "icon", "badge", "kbd", "button", "menu", "spinner", "elapsed", "rate", "shimmer", "spacer":
            return true
        case "chart":
            let kind = node.props["kind"]?.stringValue
            return kind == "spark" || kind == "heatmap"
        default:
            return false
        }
    }

    func pinVerticalChildWidth(
        _ childView: NSView,
        node: TspNode,
        to stack: NSStackView,
        inset: CGFloat = 0
    ) {
        if Self.isIntrinsicWidthLeaf(node) {
            let maxW = childView.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -inset)
            maxW.priority = .defaultHigh
            maxW.isActive = true
        } else {
            let fill = childView.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -inset)
            fill.priority = .init(998)
            fill.isActive = true
        }
    }


    /// Slots span `mainStack`'s width; the item inside decides whether it fills or hugs.
    private func pinMainSlotWidth(_ slot: NSView, inset: CGFloat) {
        let fill = slot.widthAnchor.constraint(equalTo: mainStack.widthAnchor, constant: -inset)
        fill.priority = .init(998)
        fill.isActive = true
    }

    /// Returns the sole visible screen-sized `picker` in `main` (unwrapping single-child layout containers).
    func singleScreenPickerNode(in doc: TspDocument, surface: TspSurface) -> TspNode? {
        guard let main = doc.mainNode else { return nil }
        var current = main
        while true {
            var soleVisible: TspNode?
            for cid in current.children {
                guard let child = doc.node(cid), hasVisibleContent(child, in: doc) else { continue }
                if soleVisible != nil { return nil }
                soleVisible = child
            }
            guard let only = soleVisible else { return nil }
            if only.kind == "picker" {
                return (!surface.drawsInline || only.props["size"]?.stringValue == "screen") ? only : nil
            }
            if only.kind == "col" || only.kind == "row" || only.kind == "card" || only.kind == "box" {
                current = only
                continue
            }
            return nil
        }
    }
    @discardableResult
    func reconcileMain(
        surface: TspSurface,
        doc: TspDocument,
        sans: Bool,
        isFullScreenPicker: Bool
    ) -> Bool {
        let mainChildren = doc.mainNode?.children ?? []
        if mainVisibilityCache.count > mainChildren.count + 64 {
            let liveChildren = Set(mainChildren)
            mainVisibilityCache = mainVisibilityCache.filter { liveChildren.contains($0.key) }
        }
        let rawDesiredIds = mainChildren.filter { cid in
            guard let node = doc.node(cid) else { return false }
            // Skip bare `spacer` nodes and empty containers in `main` so hidden/collapsed items never leave black voids.
            guard node.kind != "spacer" else { return false }
            // Sections with an external `head` ref can depend on a sibling's subtreeVersion.
            let canCache = !(node.kind == "section" && node.props["head"] != nil)
            if canCache, let cached = mainVisibilityCache[cid], cached.subtreeVersion == node.subtreeVersion {
                return cached.visible
            }
            let visible = hasVisibleContent(node, in: doc)
            if canCache {
                mainVisibilityCache[cid] = (node.subtreeVersion, visible)
            }
            return visible
        }
        // Collapse back-to-back duplicate compaction nodes (e.g. `Shaken · 445K → 183K` or
        // `Snapcompacted · 705K → 83K tokens` followed by a bare `Shaken`/`Snapcompacted` stub)
        // regardless of stub role or Nerd Font PUA glyphs.
        var desiredIds: [String] = []
        desiredIds.reserveCapacity(rawDesiredIds.count)
        for cid in rawDesiredIds {
            guard let node = doc.node(cid) else { continue }
            if isCompactionNode(node, in: doc),
               let prevId = desiredIds.last,
               let prev = doc.node(prevId),
               isCompactionNode(prev, in: doc) {
                let prevLabel = compactionCleanLabel(for: prev, in: doc).lowercased()
                let curLabel = compactionCleanLabel(for: node, in: doc).lowercased()
                if !curLabel.isEmpty && prevLabel.hasPrefix(curLabel) {
                    continue
                }
                if !prevLabel.isEmpty && curLabel.hasPrefix(prevLabel) {
                    desiredIds.removeLast()
                }
            }
            desiredIds.append(cid)
        }
        mainItemOrder = desiredIds
        let desiredSet = Set(desiredIds)

        var didMutate = false
        // Evict removed items from cache.
        for existingId in Array(mainItemCache.keys) where !desiredSet.contains(existingId) {
            mainLiveClockUpdaters.removeValue(forKey: existingId)
            if let removed = mainItemCache.removeValue(forKey: existingId) {
                mainStack.removeArrangedSubview(removed.slot)
                removed.slot.removeFromSuperview()
                didMutate = true
            }
        }

        mainIsFullScreenPicker = isFullScreenPicker
        updateContentWidths()
        let nowMs = ProcessInfo.processInfo.systemUptime * 1000
        var resolvedEntries: [(node: TspNode, view: NSView)] = []
        resolvedEntries.reserveCapacity(desiredIds.count)
        for childId in desiredIds {
            guard let node = doc.node(childId) else { continue }
            let view: NSView
            let containsClock: Bool

            if let cached = mainItemCache[childId],
               cached.subtreeVersion == node.subtreeVersion,
               cached.foldVersion == session.localFoldVersion,
               (!cached.hasBlobRef || cached.blobVersion == session.blobVersion) {
                view = cached.slot
                containsClock = cached.hasLiveClock
            } else {
                containsClock = subtreeHasLiveClock(node, in: doc)
                let hasBlobRef = subtreeHasBlobRef(node, in: doc)
                mainLiveClockUpdaters[childId] = []
                currentMainRootChildId = childId
                let content = buildView(for: node, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                currentMainRootChildId = nil
                if mainLiveClockUpdaters[childId]?.isEmpty == true {
                    mainLiveClockUpdaters.removeValue(forKey: childId)
                }
                let slot = TspMainItemSlot(content: content, hugsWidth: Self.isIntrinsicWidthLeaf(node))
                view = slot
                mainItemCache[childId] = (
                    view: content,
                    slot: slot,
                    subtreeVersion: node.subtreeVersion,
                    foldVersion: session.localFoldVersion,
                    blobVersion: session.blobVersion,
                    hasBlobRef: hasBlobRef,
                    hasLiveClock: containsClock
                )
                didMutate = true
            }
            if containsClock {
                hasLiveClockNodes = true
                mainHasLiveClockNodes = true
            }
            resolvedEntries.append((node: node, view: view))
        }

        let widthDelta: CGFloat = isFullScreenPicker ? 0 : -16
        func setSpacingIfChanged(_ spacing: CGFloat, after view: NSView) {
            if abs(mainStack.customSpacing(after: view) - spacing) > 0.01 {
                mainStack.setCustomSpacing(spacing, after: view)
            }
        }
        func configureSpacing() {
            guard !isFullScreenPicker else { return }
            var lastIntroView: NSView?
            var lastIntroWasWelcome = false
            var sawConversation = false
            // Consecutive one-line tool rows read as a compact list; boxed (error/confirm) or expanded
            // tools and every other item keep the normal stack gap.
            func isCompactToolRow(_ node: TspNode) -> Bool {
                guard node.kind == "tool", node.props["confirm"] == nil else { return false }
                let status = node.props["status"]?.stringValue
                guard status != "error", status != "failed" else { return false }
                // A folded tool with a `preview` still shows its body under the head.
                return node.children.isEmpty || (isFoldCollapsed(node) && Self.toolPreview(node) == .none)
            }
            var previousCompactToolView: NSView?
            for (index, entry) in resolvedEntries.enumerated() {
                let role = entry.node.role ?? ""
                let view = entry.view
                let isCompactTool = isCompactToolRow(entry.node)
                if let previousCompactToolView {
                    setSpacingIfChanged(isCompactTool ? 1 : mainStack.spacing, after: previousCompactToolView)
                }
                previousCompactToolView = isCompactTool ? view : nil
                let isWelcome = role == "omp.welcome" || role == "omp.welcome.block"
                let isNotice = role.hasPrefix("omp.notice.")
                let isTurn = role == "omp.user" || role == "omp.assistant"
                if isNotice && lastIntroWasWelcome, let prev = lastIntroView {
                    setSpacingIfChanged(8, after: prev)
                }
                if (isWelcome || isNotice) && !sawConversation {
                    lastIntroView = view
                    lastIntroWasWelcome = isWelcome
                } else if isTurn && !sawConversation {
                    sawConversation = true
                    if let intro = lastIntroView {
                        setSpacingIfChanged(14, after: intro)
                    }
                }
                if role == "omp.user" {
                    // Hover action bar floats inside the existing inter-turn margin below the card without adding height.
                    setSpacingIfChanged(13, after: view)
                } else if role == "omp.fleet.receipt" {
                    setSpacingIfChanged(8, after: view)
                } else if role == "omp.assistant" {
                    // Intermediate thinking/assistant turns followed by tool calls keep normal stack spacing;
                    // turns followed by a follow-up prompt (or ending a reply) get symmetric turn spacing.
                    let hasUsage = entry.node.children.contains { doc.node($0).map { $0.role == "omp.turn.usage" && !$0.isHidden } ?? false }
                    let nextRole = index + 1 < resolvedEntries.count ? (resolvedEntries[index + 1].node.role ?? "") : nil
                    if hasUsage || nextRole == "omp.user" {
                        setSpacingIfChanged(14, after: view)
                    } else {
                        setSpacingIfChanged(mainStack.spacing, after: view)
                    }
                }
            }
        }


        // Skip tearing down and re-adding `mainStack` when `main` views are identical (e.g. while typing in dock).
        let existingArranged = mainStack.arrangedSubviews
        if resolvedEntries.count == existingArranged.count,
           zip(resolvedEntries, existingArranged).allSatisfy({ $0.view === $1 }) {
            return didMutate
        }

        let fillInset: CGFloat = -widthDelta
        // Fast path A: same count — swap only mutated slots in-place when no replacement view
        // is already mounted at a different slot (avoids index skew on reorders).
        if !isFullScreenPicker && resolvedEntries.count == existingArranged.count {
            let existingSet = Set(existingArranged.map(ObjectIdentifier.init))
            let canSwapInPlace = (0..<resolvedEntries.count).allSatisfy { idx in
                existingArranged[idx] === resolvedEntries[idx].view
                    || !existingSet.contains(ObjectIdentifier(resolvedEntries[idx].view))
            }
            if canSwapInPlace {
                for idx in 0..<resolvedEntries.count where existingArranged[idx] !== resolvedEntries[idx].view {
                    let oldView = existingArranged[idx]
                    let newView = resolvedEntries[idx].view
                    mainStack.removeArrangedSubview(oldView)
                    oldView.removeFromSuperview()
                    mainStack.insertArrangedSubview(newView, at: idx)
                    pinMainSlotWidth(newView, inset: fillInset)
                }
                configureSpacing()
                return true
            }
        }

        // Fast path B: pure append at the end — keep all existing turns untouched.
        if !isFullScreenPicker && resolvedEntries.count > existingArranged.count,
           zip(existingArranged, resolvedEntries).allSatisfy({ $0 === $1.view }) {
            for idx in existingArranged.count..<resolvedEntries.count {
                let newView = resolvedEntries[idx].view
                mainStack.addArrangedSubview(newView)
                pinMainSlotWidth(newView, inset: fillInset)
            }
            configureSpacing()
            return true
        }

        fullScreenPickerHeightConstraint?.isActive = false
        fullScreenPickerHeightConstraint = nil

        for v in existingArranged {
            mainStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        for entry in resolvedEntries {
            let view = entry.view
            mainStack.addArrangedSubview(view)
            pinMainSlotWidth(view, inset: fillInset)
            if isFullScreenPicker {
                let hc = view.heightAnchor.constraint(equalTo: mainScrollView.contentView.heightAnchor)
                hc.isActive = true
                fullScreenPickerHeightConstraint = hc
            }
        }
        configureSpacing()
        return true
    }

    /// The editor typing goes to while `id` holds focus: `id` itself when it is an editor, else the
    /// first visible editor inside it (omp focuses its ask card, which owns the keys, not the card's
    /// open text field).
    func keyboardEditorId(forFocus id: String?, in doc: TspDocument) -> String? {
        guard let id, let focused = doc.node(id) else { return nil }
        if focused.kind == "editor" || focused.kind == "input" { return id }
        var stack = Array(focused.children.reversed())
        while let childId = stack.popLast() {
            guard let child = doc.node(childId), !child.isHidden else { continue }
            if child.kind == "editor" || child.kind == "input" { return childId }
            stack.append(contentsOf: child.children.reversed())
        }
        return nil
    }

    /// The top-level `main` child holding editor `id`; nil when `id` is no editor or not in `main`.
    func mainRootChildId(ofEditor id: String, in doc: TspDocument) -> String? {
        guard let node = doc.node(id), node.kind == "editor" || node.kind == "input",
              let main = doc.mainNode else { return nil }
        var cursor = node
        while let parentId = cursor.parentId {
            if parentId == main.id { return cursor.id }
            guard let parent = doc.node(parentId) else { return nil }
            cursor = parent
        }
        return nil
    }

    func rebuildDock(surface: TspSurface, doc: TspDocument, sans: Bool) {
        TspPalette.withSizeBump(0) { rebuildDockContent(surface: surface, doc: doc, sans: sans) }
    }

    private func rebuildDockContent(surface: TspSurface, doc: TspDocument, sans: Bool) {
        captureAskScrollOffset()
        captureTrayScrollOffset()
        agentUi.trayRenderedInCurrentDock = false
        if let anchorId = activeOptionMenuAnchorNodeId,
           doc.node(anchorId)?.isHidden != false {
            dismissActiveOptionMenu()
        }
        defer {
            if !agentUi.trayRenderedInCurrentDock {
                agentUi.resetTrayState(preserveFocusCounter: true)
            }
        }
        if !nativeEditorBox.isDescendant(of: mainScrollView) {
            isUsingNativeEditor = false
        }
        lastMountedDockEditorId = nil
        lastRenderedComposerCwd = workingDirectoryProvider?() ?? ""
        lastRenderedComposerSessionName = sessionNameProvider?() ?? ""
        dockLiveClockUpdaters.removeAll()
        dockTextUpdaters.removeAll()
        if nativeEditorBox.isDescendant(of: dockContainer) {
            nativeEditorBox.removeFromSuperview()
        }
        dockContainer.subviews.forEach { $0.removeFromSuperview() }
        guard let dock = doc.dockNode else {
            dockSeparator.isHidden = true
            dockEmptyHeightConstraint?.isActive = true
            lastDockStructuralSignature = ""
            return
        }
        isBuildingDock = true
        defer { isBuildingDock = false }
        let visibleChildren = dock.children
            .compactMap { doc.node($0) }
            .filter { $0.kind != "spacer" && $0.role != "omp.editor-gap" && hasVisibleContent($0, in: doc) }
        let holdsAsk = visibleChildren.contains { child in
            findDescendant(in: doc, root: child) { TspDocument.isInlinePromptRole($0.role) } != nil
        }
        if dockAskMaxHeightConstraint?.isActive != holdsAsk {
            dockMaxHeightConstraint?.isActive = !holdsAsk
            dockAskMaxHeightConstraint?.isActive = holdsAsk
        }
        dockSeparator.isHidden = visibleChildren.isEmpty
        dockEmptyHeightConstraint?.isActive = visibleChildren.isEmpty
        guard !visibleChildren.isEmpty else {
            lastDockStructuralSignature = ""
            return
        }

        let nowMs = ProcessInfo.processInfo.systemUptime * 1000
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 6, right: 8)
        stack.setHuggingPriority(.required, for: .vertical)

        for child in visibleChildren {
            if subtreeHasLiveClock(child, in: doc) {
                hasLiveClockNodes = true
                dockHasLiveClockNodes = true
            }
            let v = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            stack.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16).isActive = true
        }
        dockContainer.addSubview(stack)
        stack.setContentHuggingPriority(.init(1), for: .horizontal)
        let dockWidth = stack.widthAnchor.constraint(equalToConstant: min(max(0, bounds.width), Self.contentMaxWidth))
        dockWidth.priority = .init(999)
        dockStackWidthConstraint = dockWidth
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: dockContainer.centerXAnchor),
            dockWidth,
            stack.topAnchor.constraint(equalTo: dockContainer.topAnchor),
            stack.bottomAnchor.constraint(equalTo: dockContainer.bottomAnchor),
        ])
        lastDockStructuralSignature = dockStructuralSignature(
            dock: dock,
            in: doc,
            editorNodeId: lastMountedDockEditorId
        )
    }

    /// Caret-anchored layer popups (autocomplete, mention pickers) belong to the composer and keep its
    /// unbumped font sizes; other overlays read like the body.
    static func layerSizeBump(_ node: TspNode) -> CGFloat {
        node.props["anchor"]?["caret"] != nil ? 0 : TspPalette.sizeBump
    }

    @discardableResult
    func rebuildLayer(surface: TspSurface, doc: TspDocument, sans: Bool) -> Bool {
        if !pickerViewCache.isEmpty {
            pickerViewCache = pickerViewCache.filter { doc.node($0.key) != nil }
        }
        guard let layer = doc.layerNode else {
            let had = !layerHost.subviews.isEmpty
            layerHost.subviews.forEach { $0.removeFromSuperview() }
            layerHost.hasInteractiveLayerContent = false
            layerHost.isModal = false
            layerHost.layer?.backgroundColor = NSColor.clear.cgColor
            layerHost.onOutsideClick = nil
            layerOverlayLayouts.removeAll()
            tapeViewCache.removeAll()
            return had
        }
        let visibleChildren = layer.children.compactMap { doc.node($0) }.filter { hasVisibleContent($0, in: doc) }
        if visibleChildren.isEmpty {
            let had = !layerHost.subviews.isEmpty
            layerHost.subviews.forEach { $0.removeFromSuperview() }
            layerHost.hasInteractiveLayerContent = false
            layerHost.isModal = false
            layerHost.layer?.backgroundColor = NSColor.clear.cgColor
            layerHost.onOutsideClick = nil
            layerOverlayLayouts.removeAll()
            tapeViewCache.removeAll()
            return had
        }

        // Prune stale cached Work Tape views before any fast-path early returns so switching
        // directly between overlays never retains stale views.
        let visibleLayerIds = Set(visibleChildren.map(\.id))
        if !tapeViewCache.isEmpty {
            tapeViewCache = tapeViewCache.filter { visibleLayerIds.contains($0.key) }
        }

        // Fast path 1: single picker overlay already mounted — update in-place without tearing down layerHost.
        if visibleChildren.count == 1,
           visibleChildren[0].kind == "picker",
           let existingPicker = pickerViewCache[visibleChildren[0].id],
           layerHost.subviews.count == 1,
           layerHost.subviews[0] === existingPicker,
           layerOverlayLayouts.count == 1,
           visibleChildren[0].props["anchor"]?["caret"] == nil,
           ({
               let wantsScreen = visibleChildren[0].props["size"]?.stringValue == "screen"
               switch layerOverlayLayouts[0] {
               case .screenPicker: return wantsScreen
               case .modalPicker: return !wantsScreen
               default: return false
               }
           })() {
            let nowMs = ProcessInfo.processInfo.systemUptime * 1000
            TspPalette.withSizeBump(Self.layerSizeBump(visibleChildren[0])) {
                _ = buildPicker(visibleChildren[0], doc: doc, surface: surface, sans: sans, nowMs: nowMs)
            }
            updateLayerOverlayLayouts(forSize: bounds.size)
            return false
        }

        // Fast path 2: single caret-anchored autocomplete overlay with a mounted `TspListView` —
        // update the list in-place so arrow navigation and typing never reset scroll position.
        if visibleChildren.count == 1,
           visibleChildren[0].kind == "overlay",
           visibleChildren[0].props["anchor"]?["caret"] != nil,
           let listNode = findDescendant(in: doc, root: visibleChildren[0], matching: { $0.kind == "list" }),
           let existingList = listViewCache[listNode.id],
           layerHost.subviews.count == 1,
           existingList.isDescendant(of: layerHost.subviews[0]) {
            TspPalette.withSizeBump(0) { existingList.update(node: listNode, doc: doc, sans: sans) }
            return false
        }

        // Fast path 3: single Work Tape overlay already mounted — update in-place across omp's
        // periodic refresh ticks without resetting scroll or recreating `TspTapeView`.
        if visibleChildren.count == 1,
           visibleChildren[0].role == "omp.overlay.tape",
           let tapeNode = findDescendant(in: doc, root: visibleChildren[0], matching: { $0.role == "omp.tape" }),
           let existingTape = tapeViewCache[visibleChildren[0].id],
           layerHost.subviews.count == 1,
           layerHost.subviews[0] === existingTape {
            TspPalette.withSizeBump(Self.layerSizeBump(visibleChildren[0])) {
                existingTape.update(
                    overlayNode: visibleChildren[0],
                    tapeNode: tapeNode,
                    doc: doc,
                    surface: surface,
                    sans: sans
                )
            }
            updateLayerOverlayLayouts(forSize: bounds.size)
            return false
        }

        layerHost.subviews.forEach { $0.removeFromSuperview() }
        layerHost.hasInteractiveLayerContent = true
        layerHost.layer?.backgroundColor = NSColor.clear.cgColor
        layerHost.onOutsideClick = nil
        layerOverlayLayouts.removeAll()

        let nowMs = ProcessInfo.processInfo.systemUptime * 1000
        let hasModal = visibleChildren.contains { TspSession.isModalOverlayNode($0) }
        layerHost.isModal = hasModal
        if hasModal {
            layerHost.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.52).cgColor
        }

        // Wire outside-click dismissal from topmost modal overlay.
        if let top = visibleChildren.last(where: { TspSession.isModalOverlayNode($0) }) ?? visibleChildren.last {
            if let outsideProp = top.props["actions"]?["outside"] {
                if let outsideAct = outsideProp.stringValue, !outsideAct.isEmpty {
                    layerHost.onOutsideClick = { [weak self] in
                        self?.session.sendAction(surfaceId: surface.id, nodeId: top.id, rawAction: outsideAct)
                    }
                }
            } else if let escAct = Self.escapeAction(for: top) {
                layerHost.onOutsideClick = { [weak self] in
                    self?.session.sendAction(surfaceId: surface.id, nodeId: top.id, rawAction: escAct)
                }
            } else if top.kind == "picker" {
                layerHost.onOutsideClick = { [weak self] in
                    self?.session.sendAction(surfaceId: surface.id, nodeId: top.id, rawAction: "close")
                }
            } else if top.role == "omp.overlay.tape" {
                let targetId = findDescendant(in: doc, root: top, matching: { $0.role == "omp.tape" })?.id ?? top.id
                layerHost.onOutsideClick = { [weak self] in
                    self?.session.sendAction(surfaceId: surface.id, nodeId: targetId, rawAction: "fleet.tape=off")
                }
            } else if TspSession.isModalOverlayNode(top) {
                layerHost.onOutsideClick = { [weak self] in
                    self?.session.sendRawPty(Data([0x1B]))
                }
            }
        }

        for child in visibleChildren {
            let v: NSView
            if child.role == "omp.overlay.tape",
               let tapeNode = findDescendant(in: doc, root: child, matching: { $0.role == "omp.tape" }) {
                let tapeView = tapeViewCache[child.id] ?? {
                    let created = TspTapeView()
                    created.onOpenRef = { [weak self] surfaceId, nodeId, ref in
                        self?.session.sendAction(surfaceId: surfaceId, nodeId: nodeId, rawAction: "fleet.open=\(ref)")
                    }
                    created.onClose = { [weak self] surfaceId, nodeId in
                        self?.session.sendAction(surfaceId: surfaceId, nodeId: nodeId, rawAction: "fleet.tape=off")
                    }
                    tapeViewCache[child.id] = created
                    return created
                }()
                TspPalette.withSizeBump(Self.layerSizeBump(child)) {
                    tapeView.update(
                        overlayNode: child,
                        tapeNode: tapeNode,
                        doc: doc,
                        surface: surface,
                        sans: sans
                    )
                }
                v = tapeView
            } else {
                v = TspPalette.withSizeBump(Self.layerSizeBump(child)) {
                    buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                }
            }
            v.translatesAutoresizingMaskIntoConstraints = false
            layerHost.addSubview(v)

            // Size every overlay strictly via constant constraints updated from `bounds.size`
            // (never linking `v.width`/`height` or opposite edges to `layerHost`), so modal/picker
            // subtrees can never shrink, expand, or lock an `NSSplitView` pane divider.
            if child.props["anchor"]?["caret"] != nil {
                // Anchor autocomplete / mention-picker popups to `layerHost` (never to `nativeEditorBox`,
                // which is re-parented on dock rebuilds and would deactivate the leading constraint).
                let lead = v.leadingAnchor.constraint(
                    equalTo: layerHost.leadingAnchor,
                    constant: composerContentLeadingInset()
                )
                let prefWidth = v.widthAnchor.constraint(equalToConstant: 560)
                prefWidth.priority = .defaultHigh
                let minWidth = v.widthAnchor.constraint(greaterThanOrEqualToConstant: 280)
                minWidth.priority = .defaultLow
                let maxWidth = v.widthAnchor.constraint(lessThanOrEqualToConstant: 620)
                maxWidth.priority = .init(999)
                let maxHeight = v.heightAnchor.constraint(lessThanOrEqualToConstant: 260)
                maxHeight.priority = .init(999)
                NSLayoutConstraint.activate([
                    lead,
                    prefWidth,
                    minWidth,
                    maxWidth,
                    v.bottomAnchor.constraint(equalTo: dockSeparator.topAnchor, constant: -4),
                    maxHeight,
                ])
                layerOverlayLayouts.append(.caret(
                    lead: lead,
                    prefWidth: prefWidth,
                    minWidth: minWidth,
                    maxWidth: maxWidth,
                    maxHeight: maxHeight
                ))
            } else if child.kind == "picker" {
                let width = v.widthAnchor.constraint(equalToConstant: 1)
                width.priority = .init(999)
                let height = v.heightAnchor.constraint(equalToConstant: 1)
                height.priority = .init(999)
                NSLayoutConstraint.activate([
                    v.centerXAnchor.constraint(equalTo: layerHost.centerXAnchor),
                    v.centerYAnchor.constraint(equalTo: layerHost.centerYAnchor),
                    width,
                    height,
                ])
                if child.props["size"]?.stringValue == "screen" {
                    layerOverlayLayouts.append(.screenPicker(width: width, height: height))
                } else {
                    layerOverlayLayouts.append(.modalPicker(width: width, height: height, picker: v as? TspPickerView))
                }
            } else if child.props["size"]?.stringValue == "full" || child.role == "omp.overlay.tape" {
                let width = v.widthAnchor.constraint(equalToConstant: 1)
                width.priority = .init(999)
                let height = v.heightAnchor.constraint(equalToConstant: 1)
                height.priority = .init(999)
                NSLayoutConstraint.activate([
                    v.centerXAnchor.constraint(equalTo: layerHost.centerXAnchor),
                    v.centerYAnchor.constraint(equalTo: layerHost.centerYAnchor),
                    width,
                    height,
                ])
                layerOverlayLayouts.append(.fullModal(width: width, height: height))
            } else {
                // Centered modal overlay.
                let maxWidth = v.widthAnchor.constraint(lessThanOrEqualToConstant: 320)
                maxWidth.priority = .init(999)
                let minWidth = v.widthAnchor.constraint(greaterThanOrEqualToConstant: 320)
                minWidth.priority = .defaultHigh
                let maxHeight = v.heightAnchor.constraint(lessThanOrEqualToConstant: 260)
                maxHeight.priority = .init(999)
                NSLayoutConstraint.activate([
                    v.centerXAnchor.constraint(equalTo: layerHost.centerXAnchor),
                    v.centerYAnchor.constraint(equalTo: layerHost.centerYAnchor),
                    maxWidth,
                    minWidth,
                    maxHeight,
                ])
                let isLarge = child.props["size"]?.stringValue == "lg" || child.role == "omp.overlay.usage"
                layerOverlayLayouts.append(.centeredModal(
                    maxWidth: maxWidth,
                    minWidth: minWidth,
                    maxHeight: maxHeight,
                    isLarge: isLarge
                ))
            }
        }
        updateLayerOverlayLayouts(forSize: bounds.size)
        return true
    }

    /// Handles plain Escape when `omp.overlay.tape` is the topmost modal overlay (Ghostty holds
    /// first responder while a modal overlay is open). Never intercepts Escape from other modals.
    func handleTopmostTapeEscape() -> Bool {
        guard let surface = session.activeSurface,
              let layer = surface.document.layerNode else { return false }
        let doc = surface.document
        let visibleChildren = layer.children.compactMap { doc.node($0) }.filter { hasVisibleContent($0, in: doc) }
        guard let top = visibleChildren.last(where: { TspSession.isModalOverlayNode($0) }),
              top.role == "omp.overlay.tape" else {
            return false
        }
        let targetId = findDescendant(in: doc, root: top, matching: { $0.role == "omp.tape" })?.id ?? top.id
        session.sendAction(surfaceId: surface.id, nodeId: targetId, rawAction: "fleet.tape=off")
        return true
    }

    func subtreeHasLiveClock(_ node: TspNode, in doc: TspDocument) -> Bool {
        switch node.kind {
        case "spinner":
            return true
        case "elapsed":
            // A `stopped` timer is frozen.
            if node.props["stopped"]?.numberValue == nil { return true }
        case "tool":
            let status = node.props["status"]?.stringValue
            if status == "running" || status == "pending" { return true }
        case "agent":
            if node.props["status"]?.stringValue == "running",
               node.props["retry"]?.objectValue != nil {
                return true
            }
        default:
            if !node.ageStarts.isEmpty { return true }
        }
        for cid in node.children {
            if let child = doc.node(cid), subtreeHasLiveClock(child, in: doc) {
                return true
            }
        }
        return false
    }

    func subtreeHasFoldable(_ node: TspNode, in doc: TspDocument) -> Bool {
        if node.kind == "section" || node.kind == "tool" { return true }
        for cid in node.children {
            if let child = doc.node(cid), subtreeHasFoldable(child, in: doc) {
                return true
            }
        }
        return false
    }

    func subtreeHasBlobRef(_ node: TspNode, in doc: TspDocument) -> Bool {
        if let blobId = node.props["blob"]?.stringValue, !blobId.isEmpty { return true }
        for cid in node.children {
            if let child = doc.node(cid), subtreeHasBlobRef(child, in: doc) {
                return true
            }
        }
        return false
    }

    /// Returns false for empty layout containers (such as pre-mounted `dock` placeholder `col`s)
    /// so they don't add dead vertical spacing in `NSStackView`s.
    func shouldSuppressToast(_ node: TspNode) -> Bool {
        guard node.kind == "toast" else { return false }
        let text = (node.props["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return text.hasPrefix("copied")
    }

    /// Returns false for empty layout containers (such as pre-mounted `dock` placeholder `col`s)
    /// and suppressed copy toasts so they don't add dead spacing or bottom bubbles.
    func hasVisibleContent(_ node: TspNode, in doc: TspDocument) -> Bool {
        guard !node.isHidden,
              !shouldSuppressToast(node),
              !isFloatingToast(node, in: doc),
              node.role != "omp.composer.context",
              node.role != "omp.editor-gap" else { return false }
        if isBuildingDock && node.kind == "spacer" {
            return false
        }
        if node.role == "omp.tray" {
            if node.props["hidden"]?.boolValue == true {
                return false
            }
            return node.children.contains { cid in
                guard let child = doc.node(cid), !child.isHidden else { return false }
                return child.role == "omp.tray.card" || child.role == "omp.tray.peek"
            }
        }
        switch node.kind {
        case "col", "row", "buttons", "status":
            return node.children.contains { cid in
                guard let child = doc.node(cid) else { return false }
                return hasVisibleContent(child, in: doc)
            }
        case "card":
            if let headSpans = node.props["head"]?.arrayValue,
               headSpans.contains(where: { !($0["t"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                return true
            }
            if let head = node.props["head"]?.stringValue, !head.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            if let title = node.props["title"]?.stringValue, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            return node.children.contains { cid in
                guard let child = doc.node(cid) else { return false }
                return hasVisibleContent(child, in: doc)
            }
        case "icon":
            let name = node.props["name"]?.stringValue ?? ""
            return TspPalette.symbolName(forIcon: name) != nil
        case "md":
            let t = (node.props["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return !t.isEmpty
        case "text", "shimmer":
            let t = (node.props["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let hasSpans = (node.props["spans"]?.arrayValue ?? []).contains {
                !($0["t"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return !t.isEmpty || hasSpans
        case "empty":
            let t = (node.props["text"]?.stringValue ?? node.props["title"]?.stringValue ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return !t.isEmpty
        case "checklist":
            if let items = node.props["items"]?.arrayValue, !items.isEmpty { return true }
            if let phases = node.props["phases"]?.arrayValue {
                return phases.contains { !($0["items"]?.arrayValue ?? []).isEmpty }
            }
            return false
        case "rows":
            let lines = node.props["lines"]?.arrayValue ?? node.props["rows"]?.arrayValue ?? []
            return !lines.isEmpty
        case "kv", "stats":
            let items = node.props["items"]?.arrayValue ?? node.props["entries"]?.arrayValue ?? []
            return !items.isEmpty
        case "section":
            if sectionHasVisibleHeader(node, in: doc) {
                return true
            }
            let headId = sectionHeadNode(node, in: doc)?.id ?? node.props["head"]?.stringValue
            return node.children.contains { cid in
                guard cid != headId, let child = doc.node(cid) else { return false }
                return hasVisibleContent(child, in: doc)
            }
        default:
            return true
        }
    }

    /// Resolves a `section`'s header child whether referenced via `props["head"]` or keyed as `"head"`.
    func sectionHeadNode(_ node: TspNode, in doc: TspDocument) -> TspNode? {
        if let headId = node.props["head"]?.stringValue, !headId.isEmpty, let headNode = doc.node(headId) {
            return headNode
        }
        for cid in node.children {
            if let child = doc.node(cid), child.siblingKey == "head" || child.id.hasSuffix("/head") {
                return child
            }
        }
        return nil
    }

    func sectionHasVisibleHeader(_ node: TspNode, in doc: TspDocument) -> Bool {
        if let headSpans = node.props["head"]?.arrayValue,
           headSpans.contains(where: { !($0["t"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return true
        }
        if let headNode = sectionHeadNode(node, in: doc) {
            return hasVisibleContent(headNode, in: doc)
        }
        if let headId = node.props["head"]?.stringValue,
           !headId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        if let title = node.props["title"]?.stringValue,
           !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return false
    }
}
