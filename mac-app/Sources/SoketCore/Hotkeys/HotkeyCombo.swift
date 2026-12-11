import Foundation

/// Carbon 修饰键位（与 HIToolbox 中 cmdKey/shiftKey/optionKey/controlKey 数值一致）。
public enum CarbonModifier {
    public static let command: UInt32 = 1 << 8   // cmdKey
    public static let shift: UInt32 = 1 << 9     // shiftKey
    public static let option: UInt32 = 1 << 11   // optionKey
    public static let control: UInt32 = 1 << 12  // controlKey
    public static let all: UInt32 = command | shift | option | control
}

/// NSEvent.ModifierFlags 原始位（避免 Core 依赖 AppKit）。
public enum CocoaModifier {
    public static let shift: UInt = 1 << 17
    public static let control: UInt = 1 << 18
    public static let option: UInt = 1 << 19
    public static let command: UInt = 1 << 20
}

public enum HotkeyAction: String, CaseIterable, Codable, Sendable {
    // 注意：HotkeyManager 用 allCases 的下标作为热键 ID，新增动作只能追加在末尾
    case region, fullscreen, window, clipboardHistory

    public var title: String {
        switch self {
        case .region: return L("区域截图")
        case .fullscreen: return L("全屏截图")
        case .window: return L("窗口截图")
        case .clipboardHistory: return L("剪贴板历史")
        }
    }

    public var isScreenshot: Bool { self != .clipboardHistory }

    public static var screenshotActions: [HotkeyAction] { allCases.filter(\.isScreenshot) }

    /// 与 local-api 的 X-Soket-Mode 取值一致。
    public var modeHeader: String { rawValue }

    public var defaultCombo: HotkeyCombo {
        let m = CarbonModifier.option | CarbonModifier.shift
        switch self {
        case .region: return HotkeyCombo(keyCode: KeyCodes.a, modifiers: m)
        case .fullscreen: return HotkeyCombo(keyCode: KeyCodes.s, modifiers: m)
        case .window: return HotkeyCombo(keyCode: KeyCodes.w, modifiers: m)
        case .clipboardHistory: return HotkeyCombo(keyCode: KeyCodes.v, modifiers: m)
        }
    }
}

public struct HotkeyCombo: Codable, Equatable, Hashable, Sendable {
    public var keyCode: UInt32
    /// Carbon 修饰键位。
    public var modifiers: UInt32

    public init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers & CarbonModifier.all
    }

    /// 从 NSEvent 的 keyCode 与 modifierFlags.rawValue 构造。
    public init(keyCode: UInt16, cocoaModifierFlags raw: UInt) {
        var m: UInt32 = 0
        if raw & CocoaModifier.command != 0 { m |= CarbonModifier.command }
        if raw & CocoaModifier.shift != 0 { m |= CarbonModifier.shift }
        if raw & CocoaModifier.option != 0 { m |= CarbonModifier.option }
        if raw & CocoaModifier.control != 0 { m |= CarbonModifier.control }
        self.init(keyCode: UInt32(keyCode), modifiers: m)
    }

    public var hasModifier: Bool { modifiers & CarbonModifier.all != 0 }

    /// 仅 ⇧ 不算有效修饰（否则会吞掉正常输入的大写字母）。
    public var isValidGlobalHotkey: Bool {
        let nonShift = modifiers & (CarbonModifier.command | CarbonModifier.option | CarbonModifier.control)
        if nonShift != 0 { return true }
        // 允许 F1-F20 这类功能键仅配 ⇧
        return hasModifier && KeyCodes.isFunctionKey(keyCode)
    }

    /// NSEvent.ModifierFlags 原始位（用于菜单 keyEquivalentModifierMask）。
    public var cocoaModifierFlags: UInt {
        var raw: UInt = 0
        if modifiers & CarbonModifier.command != 0 { raw |= CocoaModifier.command }
        if modifiers & CarbonModifier.shift != 0 { raw |= CocoaModifier.shift }
        if modifiers & CarbonModifier.option != 0 { raw |= CocoaModifier.option }
        if modifiers & CarbonModifier.control != 0 { raw |= CocoaModifier.control }
        return raw
    }

    public var modifierSymbols: String {
        var s = ""
        if modifiers & CarbonModifier.control != 0 { s += "⌃" }
        if modifiers & CarbonModifier.option != 0 { s += "⌥" }
        if modifiers & CarbonModifier.shift != 0 { s += "⇧" }
        if modifiers & CarbonModifier.command != 0 { s += "⌘" }
        return s
    }

    /// 例如 "⌥⇧A"。
    public var displayString: String {
        modifierSymbols + KeyCodes.name(for: keyCode)
    }

    /// 菜单 keyEquivalent（小写字符）；没有合适字符时返回空串。
    public var menuKeyEquivalent: String {
        KeyCodes.menuEquivalent(for: keyCode)
    }
}
