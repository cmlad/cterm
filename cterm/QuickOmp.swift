import AppKit
import Carbon.HIToolbox

/// The global-hotkey quick omp window: one omp pane in a fixed directory, no tabs, splits, or forks.
enum QuickOmp {
    static let windowSize = NSSize(width: 720, height: 520)

    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("tmp/adhoc", isDirectory: true)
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
}

/// Non-activating floating panel hosting the quick omp window: it takes key focus without
/// activating cTerm, so cTerm's other windows stay where they are.
final class QuickOmpPanel: NSPanel {
    var keepsOffscreen = false
    /// Escape without modifiers; return true when it was handled (the panel was hidden).
    var onEscape: (() -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        keepsOffscreen ? frameRect : super.constrainFrameRect(frameRect, to: screen)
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

    /// cTerm is not the active app while this panel is key, so route menu shortcuts
    /// (copy, paste, close) through the main menu explicitly.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        return NSApp.mainMenu?.performKeyEquivalent(with: event) ?? false
    }
}

/// System-wide ⌃⌥O via Carbon `RegisterEventHotKey`: no Accessibility permission, and the
/// keystroke is consumed instead of reaching the frontmost app.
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
