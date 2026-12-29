import AppKit
import UniformTypeIdentifiers

struct UntrustedURL: Equatable {
    enum DenialReason: Equatable {
        case malformedURL
        case unsafeCharacters
        case invalidWebURL
        case inaccessibleFile
        case unsafeFile

        var message: String {
            switch self {
            case .malformedURL: "The target is not an absolute URL with a scheme."
            case .unsafeCharacters: "The target contains invisible or line-breaking characters."
            case .invalidWebURL: "The web target does not contain a valid host."
            case .inaccessibleFile: "The local target does not exist or is not a regular file or directory."
            case .unsafeFile: "Opening this local target could execute code."
            }
        }
    }

    enum Decision: Equatable {
        case allow(URL)
        case confirm(URL)
        case deny(DenialReason)
    }

    let string: String

    init(_ string: String) { self.string = string }

    var decision: Decision {
        guard !string.isEmpty else { return .deny(.malformedURL) }
        guard !Self.containsUnsafeCharacters(string) else { return .deny(.unsafeCharacters) }
        guard let url = URL(string: string),
              let scheme = url.scheme?.lowercased(), !scheme.isEmpty else {
            return .deny(.malformedURL)
        }

        switch scheme {
        case "http", "https":
            guard let host = url.host, !host.isEmpty else { return .deny(.invalidWebURL) }
            return .allow(url)
        case "mailto":
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  !components.path.isEmpty else { return .deny(.malformedURL) }
            return .allow(url)
        case "file":
            return fileDecision(for: url)
        default:
            return .confirm(url)
        }
    }

    static func containsUnsafeCharacters(_ value: String) -> Bool {
        value.unicodeScalars.contains(where: isUnsafeCharacter)
    }

    var displayString: String {
        let normalized: String
        if let url = URL(string: string), url.scheme != nil {
            normalized = url.isFileURL
                ? url.standardizedFileURL.resolvingSymlinksInPath().path
                : string
        } else {
            normalized = URL(filePath: string).standardizedFileURL.path
        }

        var result = ""
        result.reserveCapacity(normalized.count)
        for scalar in normalized.unicodeScalars {
            if Self.isUnsafeCharacter(scalar) {
                result += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    private func fileDecision(for url: URL) -> Decision {
        guard url.isFileURL, url.query == nil, url.fragment == nil else { return .deny(.malformedURL) }
        if let host = url.host, !host.isEmpty,
           host.caseInsensitiveCompare("localhost") != .orderedSame {
            return .deny(.malformedURL)
        }

        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        let values: URLResourceValues
        do {
            values = try canonical.resourceValues(forKeys: [
                .contentTypeKey, .isDirectoryKey, .isExecutableKey, .isRegularFileKey,
            ])
        } catch {
            return .deny(.inaccessibleFile)
        }
        guard values.isDirectory == true || values.isRegularFile == true else {
            return .deny(.inaccessibleFile)
        }
        guard !Self.isUnsafeFile(canonical, values: values) else { return .deny(.unsafeFile) }
        return .allow(canonical)
    }

    private static func isUnsafeFile(_ url: URL, values: URLResourceValues) -> Bool {
        if unsafePathExtensions.contains(url.pathExtension.lowercased()) { return true }
        if let type = values.contentType,
           unsafeContentTypes.contains(where: { type.conforms(to: $0) }) { return true }
        return values.isDirectory != true && values.isExecutable == true
    }

    private static func isUnsafeCharacter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00...0x1F, 0x7F...0x9F,
             0x061C, 0x200B...0x200F, 0x202A...0x202E, 0x2066...0x2069,
             0x2028...0x2029, 0x2060, 0xFEFF:
            true
        default:
            false
        }
    }

    private static let unsafePathExtensions: Set<String> = [
        "action", "app", "applescript", "class", "command", "desktop", "inetloc",
        "jar", "mobileconfig", "mpkg", "pkg", "scpt", "terminal", "tool", "url",
        "webloc", "workflow",
    ]

    private static let unsafeContentTypes: [UTType] = [.application, .executable, .script]
}

enum UntrustedURLAlert {
    static func presentConfirmation(for url: URL, displayString: String, on window: NSWindow) {
        let workspace = NSWorkspace.shared
        let handler = workspace.urlForApplication(toOpen: url)
            .map { "“\($0.deletingPathExtension().lastPathComponent)”" }
            ?? "the default application"
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Open Link from Terminal Output?"
        alert.informativeText = "This link will open in \(handler). Only continue if you recognize and trust the destination."
        alert.accessoryView = targetView(displayString)
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Open Link")
        alert.beginSheetModal(for: window) { response in
            guard response == .alertSecondButtonReturn else { return }
            _ = workspace.open(url)
        }
    }

    static func presentBlock(
        reason: UntrustedURL.DenialReason,
        displayString: String,
        on window: NSWindow
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "cTerm Blocked This Link"
        alert.informativeText = reason.message
        alert.accessoryView = targetView(displayString)
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Copy Link")
        alert.beginSheetModal(for: window) { response in
            guard response == .alertSecondButtonReturn else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(displayString, forType: .string)
        }
    }

    private static func targetView(_ target: String) -> NSView {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 480, height: 96))
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        let text = NSTextView(usingTextLayoutManager: false)
        text.frame = scroll.contentView.bounds
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = false
        text.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        text.textContainerInset = NSSize(width: 6, height: 6)
        text.string = target
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.containerSize = NSSize(width: scroll.contentSize.width, height: .greatestFiniteMagnitude)
        scroll.documentView = text
        return scroll
    }
}
