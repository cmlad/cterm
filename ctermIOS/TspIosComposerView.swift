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
    private var afterAckActions: [() -> Void] = []
    private var isSyncingFromProgram = false
    var isInsertingLiteralNewline = false
    var onLocalTextPresenceChanged: ((Bool) -> Void)?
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
                    flushAfterAckActions()
                }
            }
            return
        }

        // Program replaced text with something other than our expected draft echo:
        // discard held Submit actions so we never send Enter against stale or cleared text.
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
                afterAckActions.removeAll()
                currentLocalText = programText
                let targetCursor = min(cursor ?? (programText as NSString).length, (programText as NSString).length)
                currentLocalCursor = max(0, targetCursor)
                if let textView, textView.text != programText {
                    isSyncingFromProgram = true
                    textView.text = programText
                    textView.selectedRange = NSRange(location: currentLocalCursor, length: 0)
                    isSyncingFromProgram = false
                }
                onLocalTextPresenceChanged?(!programText.isEmpty)
            } else {
                flushAfterAckActions()
            }
        }
    }

    func handleLocalChange(newText: String, cursor: Int) {
        currentLocalText = newText
        currentLocalCursor = max(0, min(cursor, (newText as NSString).length))
        onLocalTextPresenceChanged?(!newText.isEmpty)
        if !pendingLocalExpectedTexts.isEmpty {
            hasUnsentLocalEdit = true
            return
        }
        sendCoalescedEdit()
    }

    func whenEditsAcknowledged(_ action: @escaping () -> Void) {
        if pendingLocalExpectedTexts.isEmpty && !hasUnsentLocalEdit && lastSyncedProgramText == currentLocalText {
            action()
        } else {
            afterAckActions.append(action)
            if pendingLocalExpectedTexts.isEmpty && !hasUnsentLocalEdit && lastSyncedProgramText != currentLocalText {
                pendingEditRetries = 0
                sendCoalescedEdit()
            }
        }
    }

    func submit() {
        whenEditsAcknowledged { [weak self] in
            guard let self, let session = self.session else { return }
            if session.acceptSelectedAutocomplete() {
                return
            }
            session.sendRawPty(Data([0x0D]))
        }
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
                self.afterAckActions.removeAll()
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

    private func flushAfterAckActions() {
        guard !afterAckActions.isEmpty else { return }
        let actions = afterAckActions
        afterAckActions.removeAll()
        for action in actions {
            action()
        }
    }

    // MARK: - UITextViewDelegate

    func textViewDidChange(_ textView: UITextView) {
        guard !isSyncingFromProgram else { return }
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

struct TspIosComposerView: View {
    let surfaceID: String
    let node: TspNode
    let session: TspSession
    let isBusy: Bool

    @State private var coordinator: TspIosComposerCoordinator?
    @State private var hasLocalText = false

    private var programText: String {
        node.props["text"]?.stringValue ?? node.props["value"]?.stringValue ?? ""
    }

    private var placeholder: String {
        node.props["placeholder"]?.textValue ?? "Message omp…"
    }

    private var programCursor: Int? {
        node.props["cursor"]?.intValue
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            ZStack(alignment: .topLeading) {
                if programText.isEmpty && !hasLocalText {
                    Text(placeholder)
                        .font(.system(size: 15))
                        .foregroundStyle(TspIosPalette.muted)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 9)
                        .allowsHitTesting(false)
                }
                ComposerTextViewRepresentable(
                    surfaceID: surfaceID,
                    nodeID: node.id,
                    programText: programText,
                    programCursor: programCursor,
                    session: session,
                    coordinatorBinding: $coordinator,
                    hasLocalText: $hasLocalText
                )
                .id("\(surfaceID):\(node.id)")
                .frame(minHeight: 38, maxHeight: 120)
            }
            .background(TspIosPalette.editorBg)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(TspIosPalette.border, lineWidth: 1)
            )

            if isBusy {
                Button {
                    coordinator?.interrupt()
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(TspIosPalette.error)
                }
                .accessibilityLabel("Interrupt")
            }

            Button {
                coordinator?.submit()
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(TspIosPalette.accent)
            }
            .accessibilityLabel("Send")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }
}

private struct ComposerTextViewRepresentable: UIViewRepresentable {
    let surfaceID: String
    let nodeID: String
    let programText: String
    let programCursor: Int?
    let session: TspSession
    @Binding var coordinatorBinding: TspIosComposerCoordinator?
    @Binding var hasLocalText: Bool

    func makeCoordinator() -> TspIosComposerCoordinator {
        TspIosComposerCoordinator(surfaceID: surfaceID, nodeID: nodeID, session: session)
    }

    func makeUIView(context: Context) -> UITextView {
        let tv = ComposerUITextView()
        tv.font = UIFont.systemFont(ofSize: 15)
        tv.textColor = UIColor(TspIosPalette.fg)
        tv.backgroundColor = .clear
        tv.isScrollEnabled = true
        tv.textContainerInset = UIEdgeInsets(top: 8, left: 6, bottom: 8, right: 6)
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
        context.coordinator.onLocalTextPresenceChanged = { present in
            if hasLocalText != present {
                hasLocalText = present
            }
        }
        context.coordinator.textView = tv
        context.coordinator.applyProgramText(programText, cursor: programCursor)
        DispatchQueue.main.async {
            coordinatorBinding = context.coordinator
            hasLocalText = !programText.isEmpty
        }
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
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
}
