import Foundation

/// 可以用"连按两次"触发翻译的修饰键（只认指定的一侧）。
public enum TapModifierKey: String, CaseIterable, Codable, Sendable {
    case leftControl, rightControl, leftOption, rightOption, rightCommand, off

    public static let `default`: TapModifierKey = .leftControl

    public var title: String {
        switch self {
        case .leftControl: return L("连按两次左 ⌃ Control")
        case .rightControl: return L("连按两次右 ⌃ Control")
        case .leftOption: return L("连按两次左 ⌥ Option")
        case .rightOption: return L("连按两次右 ⌥ Option")
        case .rightCommand: return L("连按两次右 ⌘ Command")
        case .off: return L("关闭")
        }
    }

    /// 菜单里显示的简短形式。
    public var shortTitle: String {
        switch self {
        case .leftControl: return L("左⌃ ×2")
        case .rightControl: return L("右⌃ ×2")
        case .leftOption: return L("左⌥ ×2")
        case .rightOption: return L("右⌥ ×2")
        case .rightCommand: return L("右⌘ ×2")
        case .off: return ""
        }
    }

    /// 虚拟键码（kVK_Control = 59、kVK_RightControl = 62 …）。
    public var keyCode: UInt16? {
        switch self {
        case .leftControl: return 59
        case .rightControl: return 62
        case .leftOption: return 58
        case .rightOption: return 61
        case .rightCommand: return 54
        case .off: return nil
        }
    }

    /// IOKit 的"设备相关"修饰位（NX_DEVICELCTLKEYMASK 等），用来区分左右两侧是否按下。
    public var deviceMask: UInt {
        switch self {
        case .leftControl: return 0x0000_0001
        case .rightControl: return 0x0000_2000
        case .leftOption: return 0x0000_0020
        case .rightOption: return 0x0000_0040
        case .rightCommand: return 0x0000_0010
        case .off: return 0
        }
    }

    /// 同一类修饰键的设备无关位（NSEvent.ModifierFlags 原始值）。
    public var familyMask: UInt {
        switch self {
        case .leftControl, .rightControl: return CocoaModifier.control
        case .leftOption, .rightOption: return CocoaModifier.option
        case .rightCommand: return CocoaModifier.command
        case .off: return 0
        }
    }
}

/// 双击修饰键检测（纯状态机，不依赖 AppKit，便于测试）。
///
/// 规则：按下到松开要短（是"点按"而不是"按住"），两次点按的间隔要短，
/// 中间按了任何其他键、其他修饰键或鼠标都作废——这样 ⌃C、⌃-点击之类的正常操作不会误触发。
public struct ModifierDoubleTapDetector: Sendable {
    public enum Input: Sendable, Equatable {
        case targetDown(TimeInterval)
        case targetUp(TimeInterval)
        /// 其他按键、其他修饰键或鼠标按下。
        case interrupt
    }

    /// 单次点按最长按住时间。
    public var maxPressDuration: TimeInterval
    /// 第一次松开到第二次按下的最长间隔。
    public var maxGap: TimeInterval

    private var downAt: TimeInterval?
    private var firstTapUpAt: TimeInterval?

    public init(maxPressDuration: TimeInterval = 0.3, maxGap: TimeInterval = 0.35) {
        self.maxPressDuration = maxPressDuration
        self.maxGap = maxGap
    }

    public mutating func reset() {
        downAt = nil
        firstTapUpAt = nil
    }

    /// 返回 true 表示刚完成一次双击。
    public mutating func handle(_ input: Input) -> Bool {
        switch input {
        case .interrupt:
            reset()
            return false

        case .targetDown(let t):
            if let up = firstTapUpAt, t - up > maxGap { firstTapUpAt = nil }
            downAt = t
            return false

        case .targetUp(let t):
            guard let down = downAt else { return false }
            downAt = nil
            guard t - down <= maxPressDuration else {
                reset()
                return false
            }
            if firstTapUpAt != nil {
                reset()
                return true
            }
            firstTapUpAt = t
            return false
        }
    }
}
