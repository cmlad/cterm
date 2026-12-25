import SwiftUI
import UIKit

@MainActor
final class TspIosComposerCoordinator: NSObject, UITextViewDelegate {
    let surfaceID: String
    let nodeID: String
    private weak var session: TspSession?
    weak var textView: UITextView?

    private(set) var lastSyncedProgramText: String = ""
    private var pendingLocalExpectedTexts: [String] = []
    private var hasUnsentLocalEdit = false
    private var pendingEditRetries = 0
    private var pendingEditTimeout: Task<Void, Never>?
    private var pendingSubmit = false
    private var isSyncingFromProgram = false
    var isInsertingLiteralNewline = false
    var onLocalTextPresenceChanged: ((Bool) -> Void)?
    var onContentHeightChanged: ((CGFloat) -> Void)?
    private var currentLocalText: String = ""
    private var currentLocalCursor: Int = 0

    static let pendingEditTimeoutSeconds: TimeInterval = 0.5
    static let maxPendingEditRetries = 3

    init(surfaceID: String, nodeID: String, session: TspSession) {
        self.surfaceID = surfaceID
        self.nodeID = nodeID
        self.session = session
    }

    deinit {
        pendingEditTimeout?.cancel()
    }

    func applyProgramText(_ programText: String, cursor: Int? = nil) {
        if let matchIdx = pendingLocalExpectedTexts.firstIndex(of: programText) {
            pendingLocalExpectedTexts.removeSubrange(0...matchIdx)
            lastSyncedProgramText = programText
            pendingEditRetries = 0
            if pendingLocalExpectedTexts.isEmpty {
                pendingEditTimeout?.cancel()
                pendingEditTimeout = nil
                if hasUnsentLocalEdit {
                    hasUnsentLocalEdit = false
                    sendCoalescedEdit()
                } else {
                    flushPendingSubmit()
                }
            }
            return
        }

        // Program replaced text with something other than our expected draft echo:
        // discard held Submit so we never send Enter against stale or cleared text.
        // When programText == lastSyncedProgramText, the producer has not changed text, so
        // preserve any recoverable local draft (e.g. after edit-retry exhaustion).
        if programText != lastSyncedProgramText {
            let exactMatch = programText == currentLocalText
            pendingLocalExpectedTexts.removeAll()
            hasUnsentLocalEdit = false
            pendingEditRetries = 0
            pendingEditTimeout?.cancel()
            pendingEditTimeout = nil
            lastSyncedProgramText = programText
            if !exactMatch {
                pendingSubmit = false
                currentLocalText = programText
                let targetCursor = min(cursor ?? (programText as NSString).length, (programText as NSString).length)
                currentLocalCursor = max(0, targetCursor)
                if let textView, textView.text != programText {
                    isSyncingFromProgram = true
                    textView.text = programText
                    textView.selectedRange = NSRange(location: currentLocalCursor, length: 0)
                    isSyncingFromProgram = false
                    notifyContentHeight(for: textView)
                }
                onLocalTextPresenceChanged?(!programText.isEmpty)
            } else {
                flushPendingSubmit()
            }
        }
    }

    func handleLocalChange(newText: String, cursor: Int) {
        currentLocalText = newText
        currentLocalCursor = max(0, min(cursor, (newText as NSString).length))
        onLocalTextPresenceChanged?(!newText.isEmpty)
        guard let session else { return }
        if !session.supportsNativeEdit {
            return
        }
        if !pendingLocalExpectedTexts.isEmpty {
            hasUnsentLocalEdit = true
            return
        }
        sendCoalescedEdit()
    }

    func submit() {
        // Commit any active iOS autocorrect / IME marked text before checking draft sync,
        // otherwise tapping Send right after typing a word can leave currentLocalText stale.
        if let tv = textView {
            if tv.markedTextRange != nil {
                tv.unmarkText()
            }
            let liveText = tv.text ?? ""
            let liveCursor = tv.selectedRange.location
            if liveText != currentLocalText {
                handleLocalChange(newText: liveText, cursor: liveCursor)
            }
        }

        guard let session else { return }
        if !session.supportsNativeEdit {
            let unsent = currentLocalText
            if !unsent.isEmpty {
                session.sendRawPty(Data(unsent.utf8))
            }
            performSubmit()
            return
        }

        if pendingLocalExpectedTexts.isEmpty && !hasUnsentLocalEdit && lastSyncedProgramText == currentLocalText {
            performSubmit()
        } else {
            // Coalesce repeated Send taps for the same pending draft into a single Enter.
            pendingSubmit = true
            if pendingLocalExpectedTexts.isEmpty && !hasUnsentLocalEdit && lastSyncedProgramText != currentLocalText {
                pendingEditRetries = 0
                sendCoalescedEdit()
            }
        }
    }

    private func performSubmit() {
        guard let session else { return }
        if session.acceptSelectedAutocomplete() {
            return
        }
        session.sendRawPty(Data([0x0D]))
    }

    func interrupt() {
        session?.sendRawPty(Data([0x03]))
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

    private func sendCoalescedEdit() {
        guard let session else { return }
        let oldLen = (lastSyncedProgramText as NSString).length
        let edit = Self.computeUTF16Edit(old: lastSyncedProgramText, new: currentLocalText)
        pendingLocalExpectedTexts.append(currentLocalText)
        session.sendEdit(
            surfaceId: surfaceID,
            nodeId: nodeID,
            from: edit.from,
            to: edit.to,
            text: edit.text,
            cursor: currentLocalCursor,
            len: oldLen
        )
        scheduleRetryTimeout()
    }

    private func scheduleRetryTimeout() {
        pendingEditTimeout?.cancel()
        pendingEditTimeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.pendingEditTimeoutSeconds))
            guard !Task.isCancelled, let self, !self.pendingLocalExpectedTexts.isEmpty else { return }
            if self.pendingEditRetries < Self.maxPendingEditRetries {
                self.pendingEditRetries += 1
                self.pendingLocalExpectedTexts.removeAll()
                self.hasUnsentLocalEdit = false
                self.sendFullDraftResync()
            } else {
                // Producer never acknowledged the draft: keep local text recoverable
                // in the field, but discard queued Submit actions so Enter is NOT sent.
                self.pendingLocalExpectedTexts.removeAll()
                self.hasUnsentLocalEdit = false
                self.pendingEditRetries = 0
                self.pendingSubmit = false
            }
        }
    }

    private func sendFullDraftResync() {
        guard let session else { return }
        let oldLen = (lastSyncedProgramText as NSString).length
        pendingLocalExpectedTexts.append(currentLocalText)
        session.sendEdit(
            surfaceId: surfaceID,
            nodeId: nodeID,
            from: 0,
            to: oldLen,
            text: currentLocalText,
            cursor: currentLocalCursor,
            len: oldLen
        )
        scheduleRetryTimeout()
    }

    private func flushPendingSubmit() {
        guard pendingSubmit else { return }
        pendingSubmit = false
        performSubmit()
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
        guard !isSyncingFromProgram else { return }
        notifyContentHeight(for: textView)
        // Do not emit intermediate IME composition edits.
        if textView.markedTextRange != nil { return }
        let text = textView.text ?? ""
        let cursor = textView.selectedRange.location
        handleLocalChange(newText: text, cursor: cursor)
    }

    func textView(
        _ textView: UITextView,
        shouldChangeTextIn range: NSRange,
        replacementText text: String
    ) -> Bool {
        if text == "\n" && !isInsertingLiteralNewline && textView.markedTextRange == nil {
            submit()
            return false
        }
        return true
    }
}

/// Standalone composer view (for non-`omp.editor` standalone `editor`/`input` nodes).
struct TspIosComposerView: View {
    let surfaceID: String
    let nodeID: String
    let nodeVersion: UInt64
    let programText: String
    let placeholder: String
    let programCursor: Int?
    let session: TspSession
    let isBusy: Bool
    let embedded: Bool
    let onCoordinatorReady: ((TspIosComposerCoordinator) -> Void)?
    let onHasTextChanged: ((Bool) -> Void)?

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
        self.nodeVersion = node.version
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
        let _ = nodeVersion
        if embedded {
            editorField
        } else {
            HStack(alignment: .bottom, spacing: 8) {
                editorField
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .background(TspIosPalette.editorBg)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(TspIosPalette.border, lineWidth: 1)
                    )

                if isBusy {
                    Button {
                        coordinator?.interrupt()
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

                Button {
                    coordinator?.submit()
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
                nodeVersion: nodeVersion,
                programText: programText,
                programCursor: programCursor,
                session: session,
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
    let nodeVersion: UInt64
    let programText: String
    let programCursor: Int?
    let session: TspSession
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
        tv.returnKeyType = .send
        tv.delegate = context.coordinator
        tv.onSubmit = { [weak coord = context.coordinator] in coord?.submit() }
        tv.onInsertNewline = { [weak coord = context.coordinator, weak tv] in
            guard let coord, let tv else { return }
            coord.isInsertingLiteralNewline = true
            tv.insertText("\n")
            coord.isInsertingLiteralNewline = false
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
        context.coordinator.textView = tv
        context.coordinator.applyProgramText(programText, cursor: programCursor)
        let coord = context.coordinator
        let readyCallback = onCoordinatorReady
        DispatchQueue.main.async {
            coordinatorBinding = coord
            readyCallback?(coord)
            let present = !programText.isEmpty
            hasLocalText = present
            externalHasText?(present)
            coord.notifyContentHeight(for: tv)
        }
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        let _ = nodeVersion
        context.coordinator.applyProgramText(programText, cursor: programCursor)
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
