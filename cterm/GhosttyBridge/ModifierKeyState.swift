import AppKit

enum ModifierKeyState {
    static func isPressed(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool? {
        let mask: UInt
        switch keyCode {
        case 0x38: mask = UInt(NX_DEVICELSHIFTKEYMASK)
        case 0x3C: mask = UInt(NX_DEVICERSHIFTKEYMASK)
        case 0x3B: mask = UInt(NX_DEVICELCTLKEYMASK)
        case 0x3E: mask = UInt(NX_DEVICERCTLKEYMASK)
        case 0x3A: mask = UInt(NX_DEVICELALTKEYMASK)
        case 0x3D: mask = UInt(NX_DEVICERALTKEYMASK)
        case 0x37: mask = UInt(NX_DEVICELCMDKEYMASK)
        case 0x36: mask = UInt(NX_DEVICERCMDKEYMASK)
        case 0x39: return flags.contains(.capsLock)
        default: return nil
        }
        return flags.rawValue & mask != 0
    }
}
