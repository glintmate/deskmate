import Foundation

/// 虚拟键码（与 HIToolbox kVK_* 一致，基于 ANSI 布局）。
public enum KeyCodes {
    public static let a: UInt32 = 0x00
    public static let s: UInt32 = 0x01
    public static let w: UInt32 = 0x0D
    public static let v: UInt32 = 0x09
    public static let p: UInt32 = 0x23
    public static let one: UInt32 = 0x12
    public static let tab: UInt32 = 0x30
    public static let returnKey: UInt32 = 0x24
    public static let keypadEnter: UInt32 = 0x4C
    public static let escape: UInt32 = 0x35
    public static let delete: UInt32 = 0x33
    public static let forwardDelete: UInt32 = 0x75
    public static let leftArrow: UInt32 = 0x7B
    public static let rightArrow: UInt32 = 0x7C
    public static let downArrow: UInt32 = 0x7D
    public static let upArrow: UInt32 = 0x7E
    public static let z: UInt32 = 0x06
    public static let c: UInt32 = 0x08

    private static let letters: [UInt32: String] = [
        0x00: "A", 0x0B: "B", 0x08: "C", 0x02: "D", 0x0E: "E", 0x03: "F", 0x05: "G",
        0x04: "H", 0x22: "I", 0x26: "J", 0x28: "K", 0x25: "L", 0x2E: "M", 0x2D: "N",
        0x1F: "O", 0x23: "P", 0x0C: "Q", 0x0F: "R", 0x01: "S", 0x11: "T", 0x20: "U",
        0x09: "V", 0x0D: "W", 0x07: "X", 0x10: "Y", 0x06: "Z",
        0x1D: "0", 0x12: "1", 0x13: "2", 0x14: "3", 0x15: "4", 0x17: "5", 0x16: "6",
        0x1A: "7", 0x1C: "8", 0x19: "9",
        0x1B: "-", 0x18: "=", 0x21: "[", 0x1E: "]", 0x2A: "\\", 0x29: ";", 0x27: "'",
        0x2B: ",", 0x2F: ".", 0x2C: "/", 0x32: "`",
    ]

    private static let functionKeys: [UInt32: String] = [
        0x7A: "F1", 0x78: "F2", 0x63: "F3", 0x76: "F4", 0x60: "F5", 0x61: "F6",
        0x62: "F7", 0x64: "F8", 0x65: "F9", 0x6D: "F10", 0x67: "F11", 0x6F: "F12",
        0x69: "F13", 0x6B: "F14", 0x71: "F15", 0x6A: "F16", 0x40: "F17", 0x4F: "F18",
        0x50: "F19", 0x5A: "F20",
    ]

    private static let special: [UInt32: String] = [
        0x24: "↩", 0x4C: "⌤", 0x30: "⇥", 0x31: L("空格"), 0x33: "⌫", 0x75: "⌦", 0x35: "⎋",
        0x7B: "←", 0x7C: "→", 0x7D: "↓", 0x7E: "↑",
        0x73: "↖", 0x77: "↘", 0x74: "⇞", 0x79: "⇟",
    ]

    /// 数字键 1–9 的键码 → 数字；其它返回 nil。
    public static func digit(for code: UInt32) -> Int? {
        let map: [UInt32: Int] = [0x12: 1, 0x13: 2, 0x14: 3, 0x15: 4, 0x17: 5, 0x16: 6, 0x1A: 7, 0x1C: 8, 0x19: 9]
        return map[code]
    }

    public static func isFunctionKey(_ code: UInt32) -> Bool { functionKeys[code] != nil }

    /// 修饰键本身的键码（录制快捷键时忽略）。
    public static func isModifierKey(_ code: UInt32) -> Bool {
        [0x37, 0x36, 0x38, 0x3C, 0x3A, 0x3D, 0x3B, 0x3E, 0x39, 0x3F].contains(code)
    }

    public static func name(for code: UInt32) -> String {
        letters[code] ?? functionKeys[code] ?? special[code] ?? L("键%@", "\(code)")
    }

    public static func menuEquivalent(for code: UInt32) -> String {
        if let l = letters[code] { return l.lowercased() }
        return ""
    }
}
