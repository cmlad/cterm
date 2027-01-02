import SwiftUI
import UIKit

@MainActor
final class TspIosComposerCoordinator: NSObject, UITextViewDelegate {
    let surfaceID: String
    private(set) var surfaceIncarnation: UInt64?
    let nodeID: String
    private weak var session: TspSession?
    weak var pane: IosPaneModel?
    weak var textView: UITextView?

    private var lastSyncedProgramText = ""
    // omp rejects edits based on a length it has not applied yet. Keep one target in flight,
    // including across retries, so a late echo can never replace the newer local draft.
    private var inFlightDraft: (text: String, cursor: Int)?
    private var pendingEditRetries = 0
    private var pendingEditTimeout: Task<Void, Never>?
    private var pendingSubmit = false
    private var isUpdatingTextView = false
    private var lastProgramNodeVersion: UInt64?
    var onLocalTextPresenceChanged: ((Bool) -> Void)?
    var onContentHeightChanged: ((CGFloat) -> Void)?
    private var currentLocalText: String = ""
    private var currentLocalCursor: Int = 0

    private static let pendingEditTimeoutSeconds: TimeInterval = 0.5
    private static let maxPendingEditRetries = 6

    init(surfaceID: String, nodeID: String, session: TspSession) {
        self.surfaceID = surfaceID
        self.surfaceIncarnation = session.activeSurface?.incarnation
        self.nodeID = nodeID
        self.session = session
    }

    deinit {
        pendingEditTimeout?.cancel()
    }

    private var activeSession: TspSession? {
        guard let session, let surface = session.activeSurface,
              surface.id == surfaceID, surface.incarnation == surfaceIncarnation else { return nil }
        return session
    }

    var isAttached: Bool {
        activeSession != nil
    }

    func updateSurfaceIncarnation(_ incarnation: UInt64, forceNodeResync: Bool = false) {
        if surfaceIncarnation != incarnation {
            surfaceIncarnation = incarnation
            lastProgramNodeVersion = nil
            inFlightDraft = nil
            pendingEditTimeout?.cancel()
            pendingEditTimeout = nil
            pendingEditRetries = 0
        } else if forceNodeResync {
            lastProgramNodeVersion = nil
        }
    }

    func applyProgramNode(_ node: TspNode) {
        guard lastProgramNodeVersion != node.version else { return }
        lastProgramNodeVersion = node.version
        applyProgramText(
            node.props["text"]?.stringValue ?? node.props["value"]?.stringValue ?? "",
            cursor: node.props["cursor"]?.intValue
        )
    }

    func restoreSavedDraftIfNeeded(_ saved: (text: String, cursor: Int)?) {
        guard let saved,
              !saved.text.isEmpty,
              !Self.sameText(saved.text, lastSyncedProgramText) else { return }
        currentLocalText = saved.text
        currentLocalCursor = max(0, min(saved.cursor, saved.text.utf16.count))
        pane?.saveUnsentComposerDraft(
            surfaceID: surfaceID,
            incarnation: surfaceIncarnation,
            nodeID: nodeID,
            text: currentLocalText,
            cursor: currentLocalCursor
        )
        if let textView {
            isUpdatingTextView = true
            textView.text = currentLocalText
            textView.selectedRange = NSRange(location: currentLocalCursor, length: 0)
            isUpdatingTextView = false
            notifyContentHeight(for: textView)
        }
        onLocalTextPresenceChanged?(true)
        advanceDraft()
    }

    func handleConnectionReady() {
        guard activeSession != nil else { return }
        let needsSync = inFlightDraft != nil
            || pendingSubmit
            || !Self.sameText(lastSyncedProgramText, currentLocalText)
        guard needsSync else { return }
        pendingEditTimeout?.cancel()
        pendingEditTimeout = nil
        pendingEditRetries = 0
        if let inFlight = inFlightDraft, !Self.sameText(inFlight.text, currentLocalText) {
            inFlightDraft = nil
        }
        advanceDraft()
    }

    func detach() {
        pane?.unregisterComposer(self)
        pane = nil
        textView = nil
        session = nil
        pendingEditTimeout?.cancel()
    }

    func applyProgramText(_ programText: String, cursor: Int? = nil) {
        guard !Self.sameText(programText, lastSyncedProgramText) else { return }
        if let textView, textView.markedTextRange == nil, let liveText = textView.text,
           !Self.sameText(liveText, currentLocalText) {
            recordLocalDraft(liveText, cursor: textView.selectedRange.location)
        }
        let hasLocalDraft = textView?.markedTextRange != nil
            || (session?.supportsNativeEdit == true
                && (inFlightDraft != nil || !Self.sameText(currentLocalText, lastSyncedProgramText)))
        lastSyncedProgramText = programText

        inFlightDraft = nil
        pendingEditTimeout?.cancel()
        pendingEditTimeout = nil
        pendingEditRetries = 0

        if hasLocalDraft {
            // An intermediate echo or producer-side change is a new edit base, not permission
            // to overwrite UIKit's draft. Enter is released only once the whole draft matches.
            advanceDraft()
            return
        }

        currentLocalText = programText
        let length = programText.utf16.count
        currentLocalCursor = max(0, min(cursor ?? length, length))
        pane?.clearUnsentComposerDraft(surfaceID: surfaceID, incarnation: surfaceIncarnation, nodeID: nodeID)
        if let textView {
            isUpdatingTextView = true
            textView.text = programText
            textView.selectedRange = NSRange(location: currentLocalCursor, length: 0)
            isUpdatingTextView = false
            notifyContentHeight(for: textView)
        }
        onLocalTextPresenceChanged?(!programText.isEmpty)
    }

    func handleLocalChange(newText: String, cursor: Int) {
        recordLocalDraft(newText, cursor: cursor)
        advanceDraft()
    }

    private func recordLocalDraft(_ text: String, cursor: Int) {
        let presenceChanged = currentLocalText.isEmpty != text.isEmpty
        currentLocalText = text
        currentLocalCursor = max(0, min(cursor, text.utf16.count))
        if Self.sameText(currentLocalText, lastSyncedProgramText) || currentLocalText.isEmpty {
            pane?.clearUnsentComposerDraft(surfaceID: surfaceID, incarnation: surfaceIncarnation, nodeID: nodeID)
        } else {
            pane?.saveUnsentComposerDraft(
                surfaceID: surfaceID,
                incarnation: surfaceIncarnation,
                nodeID: nodeID,
                text: currentLocalText,
                cursor: currentLocalCursor
            )
        }
        if presenceChanged {
            onLocalTextPresenceChanged?(!text.isEmpty)
        }
    }

    func submit() {
        guard let session = activeSession else { return }
        if let textView {
            // Capture live UIKit text, including autocorrect or an active IME composition,
            // before deciding which draft has to be acknowledged.
            if textView.markedTextRange != nil {
                isUpdatingTextView = true
                textView.unmarkText()
                isUpdatingTextView = false
            }
            recordLocalDraft(textView.text ?? "", cursor: textView.selectedRange.location)
        }

        guard session.supportsNativeEdit else {
            if !session.acceptSelectedAutocomplete() {
                // Text and Enter must be admitted as one input operation. Otherwise a full
                // input queue can reject the text but still accept the shorter Enter write.
                var bytes = Data(currentLocalText.utf8)
                bytes.append(0x0D)
                session.sendRawPty(bytes)
            }
            pane?.clearUnsentComposerDraft(surfaceID: surfaceID, incarnation: surfaceIncarnation, nodeID: nodeID)
            return
        }

        if let inFlight = inFlightDraft, !Self.sameText(inFlight.text, currentLocalText) {
            inFlightDraft = nil
            pendingEditTimeout?.cancel()
            pendingEditTimeout = nil
            pendingEditRetries = 0
        }
        pendingSubmit = true
        advanceDraft()
    }

    private static func sameText(_ left: String, _ right: String) -> Bool {
        // Swift equality is canonically equivalent; native edit offsets refer to exact units.
        left.utf8.elementsEqual(right.utf8)
    }

    func interrupt() {
        pendingSubmit = false
        session?.interrupt()
    }

    static func computeUTF16Edit(old: String, new: String) -> (from: Int, to: Int, text: String) {
        let oldNS = old as NSString
        let newNS = new as NSString
        let oldLen = oldNS.length
        let newLen = newNS.length

        var prefix = 0
        let minLen = min(oldLen, newLen)
        while prefix < minLen && oldNS.character(at: prefix) == newNS.character(at: prefix) {
            prefix += 1
        }
        // Never split a UTF-16 surrogate pair at the prefix boundary.
        if prefix > 0, isHighSurrogate(oldNS.character(at: prefix - 1)) {
            prefix -= 1
        }

        var oldSuffix = oldLen
        var newSuffix = newLen
        while oldSuffix > prefix && newSuffix > prefix
            && oldNS.character(at: oldSuffix - 1) == newNS.character(at: newSuffix - 1) {
            oldSuffix -= 1
            newSuffix -= 1
        }
        // Never split a UTF-16 surrogate pair at the suffix boundary.
        if ((oldSuffix < oldLen && isLowSurrogate(oldNS.character(at: oldSuffix)))
            || (newSuffix < newLen && isLowSurrogate(newNS.character(at: newSuffix)))),
           oldSuffix < oldLen, newSuffix < newLen {
            oldSuffix += 1
            newSuffix += 1
        }

        let inserted = newNS.substring(with: NSRange(location: prefix, length: newSuffix - prefix))
        return (prefix, oldSuffix, inserted)
    }

    private static func isHighSurrogate(_ unit: unichar) -> Bool {
        unit >= 0xD800 && unit <= 0xDBFF
    }

    private static func isLowSurrogate(_ unit: unichar) -> Bool {
        unit >= 0xDC00 && unit <= 0xDFFF
    }

    private func advanceDraft() {
        guard let session = activeSession, session.supportsNativeEdit, textView?.markedTextRange == nil else { return }

        if let inFlightDraft {
            if pendingEditTimeout == nil {
                pendingEditRetries = 0
                sendEdit(toward: inFlightDraft)
            }
        } else if !Self.sameText(lastSyncedProgramText, currentLocalText) {
            let draft = (text: currentLocalText, cursor: currentLocalCursor)
            inFlightDraft = draft
            sendEdit(toward: draft)
        } else {
            pane?.clearUnsentComposerDraft(surfaceID: surfaceID, incarnation: surfaceIncarnation, nodeID: nodeID)
            if pendingSubmit && (pane == nil || pane?.isConnectionReady == true) {
                pendingSubmit = false
                if !session.acceptSelectedAutocomplete() {
                    session.sendRawPty(Data([0x0D]))
                }
            }
        }
    }

    private func sendEdit(toward draft: (text: String, cursor: Int)) {
        guard let session = activeSession else { return }
        let edit = Self.computeUTF16Edit(old: lastSyncedProgramText, new: draft.text)
        pendingEditTimeout?.cancel()
        pendingEditTimeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.pendingEditTimeoutSeconds))
            guard !Task.isCancelled else { return }
            self?.retryPendingEdit()
        }
        session.sendEdit(
            surfaceId: surfaceID,
            nodeId: nodeID,
            from: edit.from,
            to: edit.to,
            text: edit.text,
            cursor: draft.cursor,
            len: lastSyncedProgramText.utf16.count
        )
    }

    func retryPendingEdit() {
        pendingEditTimeout?.cancel()
        pendingEditTimeout = nil
        // Stop automatic retries, but honor a late acknowledgement or an explicit retry.
        guard let inFlightDraft, pendingEditRetries < Self.maxPendingEditRetries else { return }
        pendingEditRetries += 1
        sendEdit(toward: inFlightDraft)
    }

    func notifyContentHeight(for textView: UITextView) {
        let width = textView.bounds.width
        guard width > 0 else { return }
        let fitting = textView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let clamped = min(132, max(38, ceil(fitting)))
        onContentHeightChanged?(clamped)
    }

    // MARK: - UITextViewDelegate

    func textViewDidChange(_ textView: UITextView) {
        guard !isUpdatingTextView else { return }
        notifyContentHeight(for: textView)
        // Do not emit intermediate IME composition edits.
        if textView.markedTextRange != nil { return }
        let text = textView.text ?? ""
        let cursor = textView.selectedRange.location
        handleLocalChange(newText: text, cursor: cursor)
    }

}

/// Standalone composer view (for non-`omp.editor` standalone `editor`/`input` nodes).
struct TspIosComposerView: View {
    let surfaceID: String
    let nodeID: String
    let programText: String
    let placeholder: String
    let programCursor: Int?
    let session: TspSession
    let isBusy: Bool
    let embedded: Bool
    let onCoordinatorReady: ((TspIosComposerCoordinator) -> Void)?
    let onHasTextChanged: ((Bool) -> Void)?

    @Environment(IosPaneModel.self) private var pane: IosPaneModel?
    @State private var coordinator: TspIosComposerCoordinator?
    @State private var hasLocalText = false
    @State private var editorHeight: CGFloat = 38

    init(
        surfaceID: String,
        node: TspNode,
        session: TspSession,
        isBusy: Bool,
        embedded: Bool = false,
        onCoordinatorReady: ((TspIosComposerCoordinator) -> Void)? = nil,
        onHasTextChanged: ((Bool) -> Void)? = nil
    ) {
        self.surfaceID = surfaceID
        self.nodeID = node.id
        self.programText = node.props["text"]?.stringValue ?? node.props["value"]?.stringValue ?? ""
        let rawPlaceholder = node.props["placeholder"]?.textValue ?? ""
        // omp puts the session title in the composer placeholder; we now show that title in the
        // navigation header, so avoid duplicating it inside the input box (matching macOS).
        if let cleaned = IosPaneModel.cleanedSessionTitle(rawPlaceholder),
           !IosPaneModel.isGenericComposerPlaceholder(cleaned) {
            self.placeholder = "Message omp…"
        } else {
            self.placeholder = rawPlaceholder.isEmpty ? "Message omp…" : rawPlaceholder
        }
        self.programCursor = node.props["cursor"]?.intValue
        self.session = session
        self.isBusy = isBusy
        self.embedded = embedded
        self.onCoordinatorReady = onCoordinatorReady
        self.onHasTextChanged = onHasTextChanged
    }

    private var canSend: Bool {
        !programText.isEmpty || hasLocalText
    }

    var body: some View {
        if embedded {
            editorField
        } else {
            HStack(alignment: .bottom, spacing: 8) {
                if isBusy {
                    Button {
                        if let coordinator, coordinator.isAttached {
                            coordinator.interrupt()
                        } else {
                            session.interrupt()
                        }
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(TspIosPalette.error)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Interrupt")
                }

                editorField
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .background(TspIosPalette.editorBg)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(TspIosPalette.border, lineWidth: 1)
                    )

                Button {
                    if let coordinator, coordinator.isAttached {
                        coordinator.submit()
                    } else if canSend {
                        session.sendRawPty(Data([0x0D]))
                    }
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(canSend ? Color.black : TspIosPalette.muted)
                        .frame(width: 34, height: 34)
                        .background(canSend ? TspIosPalette.fg : TspIosPalette.pillBg)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Send")
            }
        }
    }

    private var editorField: some View {
        ZStack(alignment: .topLeading) {
            if programText.isEmpty && !hasLocalText {
                Text(placeholder)
                    .font(TspIosPalette.bodyFont(size: 15, weight: .regular))
                    .foregroundStyle(TspIosPalette.muted)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                    .allowsHitTesting(false)
            }
            ComposerTextViewRepresentable(
                surfaceID: surfaceID,
                nodeID: nodeID,
                programText: programText,
                programCursor: programCursor,
                session: session,
                pane: pane,
                coordinatorBinding: $coordinator,
                hasLocalText: $hasLocalText,
                editorHeight: $editorHeight,
                onCoordinatorReady: onCoordinatorReady,
                onHasTextChanged: onHasTextChanged
            )
            .id("\(surfaceID):\(nodeID)")
            .frame(height: editorHeight)
        }
    }
}

private struct ComposerTextViewRepresentable: UIViewRepresentable {
    let surfaceID: String
    let nodeID: String
    let programText: String
    let programCursor: Int?
    let session: TspSession
    let pane: IosPaneModel?
    @Binding var coordinatorBinding: TspIosComposerCoordinator?
    @Binding var hasLocalText: Bool
    @Binding var editorHeight: CGFloat
    let onCoordinatorReady: ((TspIosComposerCoordinator) -> Void)?
    let onHasTextChanged: ((Bool) -> Void)?

    func makeCoordinator() -> TspIosComposerCoordinator {
        TspIosComposerCoordinator(surfaceID: surfaceID, nodeID: nodeID, session: session)
    }

    func makeUIView(context: Context) -> UITextView {
        let tv = ComposerUITextView()
        tv.font = TspPalette.unscaledBodyFont(size: 15, weight: .regular)
        tv.textColor = TspPalette.fg
        tv.tintColor = TspPalette.fg
        tv.backgroundColor = .clear
        tv.isScrollEnabled = true
        tv.textContainerInset = UIEdgeInsets(top: 9, left: 6, bottom: 8, right: 6)
        tv.keyboardAppearance = .dark
        tv.returnKeyType = .default
        tv.delegate = context.coordinator
        tv.onSubmit = { [weak coord = context.coordinator] in coord?.submit() }
        tv.onInsertNewline = { [weak tv] in
            tv?.insertText("\n")
        }
        let hasLocalTextBinding = _hasLocalText
        let editorHeightBinding = _editorHeight
        let externalHasText = onHasTextChanged
        context.coordinator.onLocalTextPresenceChanged = { present in
            DispatchQueue.main.async {
                if hasLocalTextBinding.wrappedValue != present {
                    hasLocalTextBinding.wrappedValue = present
                }
                externalHasText?(present)
            }
        }
        context.coordinator.onContentHeightChanged = { height in
            DispatchQueue.main.async {
                if abs(editorHeightBinding.wrappedValue - height) > 0.5 {
                    editorHeightBinding.wrappedValue = height
                }
            }
        }
        let coord = context.coordinator
        coord.textView = tv
        if let pane {
            pane.registerComposer(coord)
        } else {
            coord.applyProgramText(programText, cursor: programCursor)
        }
        let readyCallback = onCoordinatorReady
        DispatchQueue.main.async {
            guard coord.textView === tv else { return }
            coordinatorBinding = coord
            readyCallback?(coord)
            let present = !tv.text.isEmpty
            hasLocalText = present
            externalHasText?(present)
            coord.notifyContentHeight(for: tv)
        }
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        if pane == nil {
            context.coordinator.applyProgramText(programText, cursor: programCursor)
        }
    }

    static func dismantleUIView(_ uiView: UITextView, coordinator: TspIosComposerCoordinator) {
        coordinator.detach()
    }
}

private final class ComposerUITextView: UITextView {
    var onSubmit: (() -> Void)?
    var onInsertNewline: (() -> Void)?

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if markedTextRange == nil {
            for press in presses {
                if let key = press.key, key.keyCode == .keyboardReturnOrEnter {
                    if key.modifierFlags.contains(.shift) {
                        onInsertNewline?()
                    } else {
                        onSubmit?()
                    }
                    return
                }
            }
        }
        super.pressesBegan(presses, with: event)
    }

    override var keyCommands: [UIKeyCommand]? {
        [
            UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(handleEnterKey)),
            UIKeyCommand(input: "\r", modifierFlags: [.shift], action: #selector(handleShiftEnterKey)),
        ]
    }

    @objc private func handleEnterKey() {
        guard markedTextRange == nil else { return }
        onSubmit?()
    }

    @objc private func handleShiftEnterKey() {
        guard markedTextRange == nil else { return }
        onInsertNewline?()
    }
}
