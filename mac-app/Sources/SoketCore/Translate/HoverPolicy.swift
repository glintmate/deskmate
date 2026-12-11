import CoreGraphics
import Foundation

/// 悬停取词的修饰键：按住它把鼠标停在词上就会弹出翻译。
public enum HoverModifier: String, CaseIterable, Codable, Sendable {
    case off, option, command, shift

    public static let `default`: HoverModifier = .option

    public var title: String {
        switch self {
        case .off: return L("关闭")
        case .option: return L("按住 ⌥ Option 悬停")
        case .command: return L("按住 ⌘ Command 悬停")
        case .shift: return L("按住 ⇧ Shift 悬停")
        }
    }

    /// NSEvent.ModifierFlags 原始位。
    public var cocoaMask: UInt {
        switch self {
        case .off: return 0
        case .option: return CocoaModifier.option
        case .command: return CocoaModifier.command
        case .shift: return CocoaModifier.shift
        }
    }

    /// 只按着这一个修饰键（多按了别的就不算，避免和 ⌥⌘ 之类的快捷键冲突）。
    public func isExclusivelyHeld(cocoaFlags raw: UInt) -> Bool {
        guard self != .off else { return false }
        let all = CocoaModifier.command | CocoaModifier.option | CocoaModifier.shift | CocoaModifier.control
        return raw & all == cocoaMask
    }
}

/// 悬停弹窗的开关规则（纯逻辑，AppKit 坐标）。
public enum HoverPolicy {
    /// 鼠标停稳多久才去取词。
    public static let dwell: TimeInterval = 0.35
    /// 判定"离开"后再等多久才真正关闭（给鼠标从单词移到弹窗的路上留余量）。
    public static let closeGrace: TimeInterval = 0.3

    /// 鼠标移动后，悬停弹窗是否应该（在 closeGrace 之后）关闭。
    /// - Parameters:
    ///   - mouse: 当前鼠标位置
    ///   - wordRect: 被取词的单词在屏幕上的矩形（截屏识别取不到时为 nil）
    ///   - popupRect: 弹窗的矩形
    ///   - modifierHeld: 悬停修饰键是否还按着
    ///
    /// 规则：鼠标在弹窗上（正在看或要点按钮）、在单词上、或在单词和弹窗之间的"通道"里时不关；
    /// 取不到单词位置时，只要修饰键还按着就不关（否则无法判断鼠标是不是还在词上）。其余情况关闭。
    public static func shouldClose(mouse: CGPoint, wordRect: CGRect?, popupRect: CGRect, modifierHeld: Bool) -> Bool {
        if popupRect.insetBy(dx: -popupMargin, dy: -popupMargin).contains(mouse) { return false }
        guard let word = wordRect, !word.isEmpty else { return !modifierHeld }
        if word.insetBy(dx: -wordMargin, dy: -wordMargin).contains(mouse) { return false }
        // 通道：单词和弹窗外接矩形。弹窗总是贴着单词出现，这个范围只比两者多出中间的空隙
        return !word.union(popupRect).contains(mouse)
    }

    /// 鼠标离弹窗边缘多近仍算"在弹窗上"（点。边框阴影附近容易滑出去）。
    static let popupMargin: CGFloat = 6
    /// 鼠标离单词多近仍算"在单词上"（点。单词矩形贴着字形，很窄）。
    static let wordMargin: CGFloat = 4
}
