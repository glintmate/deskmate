import AppKit
import ApplicationServices
import Carbon.HIToolbox
import SoketCore

/// 把历史记录粘贴到前台 App：临时写入剪贴板 → 模拟 ⌘V → 约 400ms 后恢复原剪贴板。
@MainActor
final class ClipboardPaster {
    private let manager: ClipboardManager
    private var accessibilityRequested = false

    /// 面板关闭到发送 ⌘V 之间的等待，让键盘焦点回到目标 App。
    static let pasteDelay: TimeInterval = 0.08
    /// 发送 ⌘V 到恢复原剪贴板之间的等待。
    static let restoreDelay: TimeInterval = 0.4

    init(manager: ClipboardManager) {
        self.manager = manager
    }

    func paste(_ item: ClipboardItem) {
        // 先把尚未轮询到的外部复制记下来，避免被临时写入"吞掉"
        manager.pollNow()
        guard let content = manager.pasteboardContent(for: item) else {
            HUDToast.shared.show(L("这条记录的内容已丢失"))
            manager.delete(item)
            return
        }
        performPaste(content) { [manager] in manager.copyOnly(item) }
    }

    /// 粘贴图片中识别出的文字（不新建、不移动记录）。
    func pasteOCRText(of item: ClipboardItem) {
        manager.pollNow()
        guard let content = manager.ocrTextContent(for: item) else {
            NSSound.beep()
            return
        }
        performPaste(content) { [manager] in manager.writeToPasteboard(content) }
    }

    /// 临时写入 → 模拟 ⌘V → 恢复。无法模拟按键时调用 `fallbackCopy` 把内容留在剪贴板。
    private func performPaste(_ content: PasteboardSnapshot, fallbackCopy: () -> Void) {
        if IsSecureEventInputEnabled() {
            fallbackCopy()
            HUDToast.shared.show(L("当前输入框禁止模拟粘贴，已复制到剪贴板"))
            return
        }

        guard AXIsProcessTrusted() else {
            fallbackCopy()
            HUDToast.shared.show(L("已复制，按 ⌘V 粘贴（开启辅助功能权限后可自动粘贴）"))
            // 每次启动只请求一次，由系统弹出授权提示
            if !accessibilityRequested {
                accessibilityRequested = true
                SystemPermission.requestAccessibility()
            }
            return
        }

        let session = TemporaryPasteSession(pasteboard: manager.pasteboard)
        manager.noteSelfWrite(changeCount: session.writeTemporary(content))

        DispatchQueue.main.asyncAfter(deadline: .now() + Self.pasteDelay) { [weak self] in
            MainActor.assumeIsolated {
                Self.postCommandV()
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.restoreDelay) {
                    MainActor.assumeIsolated {
                        if let cc = session.restoreIfUnchanged() {
                            self?.manager.noteSelfWrite(changeCount: cc)
                        }
                    }
                }
            }
        }
    }

    static func postCommandV() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let keyCode = CGKeyCode(KeyCodes.v)
        let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
}
