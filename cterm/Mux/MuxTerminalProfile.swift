import Foundation

nonisolated enum MuxTerminalProfile {
    static let term = "xterm-256color"
    static let colorterm = "truecolor"
    static let program = TspCapabilities.termName
    static let programVersion = TspCapabilities.termVersion

    static let background = RGB(0x00, 0x00, 0x00)
    static let foreground = RGB(0xc7, 0xc7, 0xc7)
    static let cursor = RGB(0xc7, 0xc7, 0xc7)
    static let palette: [RGB] = [
        RGB(0x00, 0x00, 0x00), RGB(0xff, 0x26, 0x00),
        RGB(0x00, 0xf9, 0x00), RGB(0xff, 0xf9, 0x00),
        RGB(0x57, 0x83, 0xdd), RGB(0xac, 0x28, 0xac),
        RGB(0x00, 0xfd, 0xff), RGB(0xc7, 0xc7, 0xc7),
        RGB(0x80, 0x80, 0x80), RGB(0xff, 0x26, 0x00),
        RGB(0x00, 0xf9, 0x00), RGB(0xff, 0xf9, 0x00),
        RGB(0x57, 0x83, 0xdd), RGB(0xac, 0x28, 0xac),
        RGB(0x00, 0xfd, 0xff), RGB(0xff, 0xff, 0xff),
    ]

    nonisolated struct RGB: Equatable, Sendable {
        let red: UInt8
        let green: UInt8
        let blue: UInt8

        init(_ red: UInt8, _ green: UInt8, _ blue: UInt8) {
            self.red = red
            self.green = green
            self.blue = blue
        }

        var hex: String { String(format: "#%02x%02x%02x", red, green, blue) }
    }

    static var ghosttyConfigurationArguments: [String] {
        var result = [
            "cterm",
            "--keybind=clear",
            "--keybind=shift+enter=text:\\n",
            "--keybind=alt+left=esc:b",
            "--keybind=alt+right=esc:f",
            "--keybind=super+left=text:\\x01",
            "--keybind=super+right=text:\\x05",
            "--keybind=super+backspace=text:\\x15",
            "--term=\(term)",
            "--shell-integration=none",
            "--window-theme=dark",
            "--copy-on-select=clipboard",
            "--cursor-style=block",
            "--cursor-style-blink=false",
            "--scrollback-limit=500000000",
            "--selection-word-chars= \t'\"│`|:;()[]{}<>$@",
            "--font-family=Monaco",
            "--font-size=12",
            "--font-thicken=true",
            "--font-thicken-strength=200",
            "--bold-color=bright",
            "--background=\(background.hex)",
            "--foreground=\(foreground.hex)",
            "--cursor-color=\(cursor.hex)",
            "--cursor-text=#ffffff",
            "--selection-background=#c1def8",
            "--selection-foreground=#000000",
        ]
        result.append(contentsOf: palette.enumerated().map { "--palette=\($0.offset)=\($0.element.hex)" })
        return result
    }

    static func environment(version: String) -> [String: String] {
        [
            "TERM": term,
            "COLORTERM": colorterm,
            "TERM_PROGRAM": program,
            "TERM_PROGRAM_VERSION": version,
        ]
    }
}
