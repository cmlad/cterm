import AppKit
import Carbon.HIToolbox

/// The global-hotkey quick omp window: one omp pane in a fixed directory, no tabs, splits, or forks.
enum QuickOmp {
    static let windowSize = NSSize(width: 720, height: 780)

    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("temp/adhoc", isDirectory: true)
    }

    /// Creates `directory`, then returns the shell input that runs `omp` (or `omp -r`, its session
    /// picker) there. The trailing `exit` ends the pane when omp quits, which closes the window.
    /// (Not `exec`: zsh hands the terminal back to `login` on exec, so the pane's cwd/executable
    /// metadata would describe `login` instead of omp.)
    static func launchCommand(resume: Bool) -> String {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let omp = resume ? "omp -r" : "omp"
        return " cd \(OmpForkCommand.shellQuote(directory.path)) && \(omp); exit\n"
    }

    @MainActor
    static func makeButtons(newAction: Selector?, historyAction: Selector?) -> [NSButton] {
        [
            makeButton(
                title: "New", shortcut: "⌘N", symbol: "plus", toolTip: "Start a new omp session (⌘N)",
                action: newAction
            ),
            makeButton(
                title: "History", shortcut: "⌘H", symbol: "clock.arrow.circlepath", toolTip: "Resume a previous omp session (⌘H)",
                action: historyAction
            ),
        ]
    }

    @MainActor
    private static func makeButton(
        title: String,
        shortcut: String,
        symbol: String,
        toolTip: String,
        action: Selector?
    ) -> NSButton {
        let button = NSButton(title: title, target: nil, action: action)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        button.imagePosition = .imageLeading
        button.isBordered = false
        button.contentTintColor = .secondaryLabelColor
        let font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        button.font = font
        let attributed = NSMutableAttributedString(
            string: title,
            attributes: [
                .font: font,
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
        )
        attributed.append(NSAttributedString(
            string: " \(shortcut)",
            attributes: [
                .font: font,
                .foregroundColor: NSColor.tertiaryLabelColor,
            ]
        ))
        button.attributedTitle = attributed
        button.toolTip = toolTip
        button.sizeToFit()
        return button
    }
}

/// Regular window hosting the quick omp pane: it stays open when focus moves elsewhere and takes
/// part in app/window switching like any other cTerm window.
final class QuickOmpWindow: NSWindow {
    var keepsOffscreen = false
    /// Escape without modifiers; return true when it was handled (the window was hidden).
    var onEscape: (() -> Bool)?
    /// ⌘N without other modifiers; return true when handled (starts a new quick omp session).
    var onNewSession: (() -> Bool)?
    /// ⌘H without other modifiers; return true when handled (opens quick omp session history).
    var onHistory: (() -> Bool)?

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        keepsOffscreen ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown,
           event.modifierFlags.intersection([.shift, .control, .option, .command]) == .command,
           let key = event.charactersIgnoringModifiers?.lowercased() {
            switch key {
            case "n":
                if event.isARepeat { return true }
                if onNewSession?() == true { return true }
            case "h":
                if event.isARepeat { return true }
                if onHistory?() == true { return true }
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown,
           event.keyCode == UInt16(kVK_Escape),
           event.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty,
           onEscape?() == true {
            return
        }
        super.sendEvent(event)
    }
}

/// System-wide ⌃⌥O via Carbon `RegisterEventHotKey`: no Accessibility permission, and the
/// keystroke is consumed instead of reaching the frontmost app.
@MainActor
enum QuickOmpHotKey {
    private static var hotKeyRef: EventHotKeyRef?
    private static var handlerRef: EventHandlerRef?
    private static var action: (() -> Void)?

    static func register(action: @escaping () -> Void) {
        guard hotKeyRef == nil else { return }
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let installed = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, _ in
                MainActor.assumeIsolated { QuickOmpHotKey.action?() }
                return noErr
            },
            1, &spec, nil, &handlerRef
        )
        guard installed == noErr else {
            NSLog("cterm: quick omp hotkey handler failed: %d", installed)
            return
        }
        let id = EventHotKeyID(signature: OSType(0x6354_4F4D) /* 'cTOM' */, id: 1)
        let registered = RegisterEventHotKey(
            UInt32(kVK_ANSI_O), UInt32(controlKey | optionKey), id,
            GetApplicationEventTarget(), 0, &hotKeyRef
        )
        guard registered == noErr else {
            NSLog("cterm: quick omp hotkey ⌃⌥O registration failed: %d", registered)
            RemoveEventHandler(handlerRef)
            handlerRef = nil
            return
        }
        self.action = action
    }

    static func unregister() {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
        hotKeyRef = nil
        handlerRef = nil
        action = nil
    }
}
