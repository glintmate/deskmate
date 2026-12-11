import AppKit
import ApplicationServices
import Carbon.HIToolbox
import SoketCore

/// 取前台 App 里选中的文字：先读辅助功能接口，读不到再模拟 ⌘C 并把剪贴板恢复原样。
@MainActor
final class SelectedTextGrabber {
    enum GrabError: Error {
        case noPermission, secureInput, nothingSelected
    }

    private let clipboard: ClipboardManager

    init(clipboard: ClipboardManager) {
        self.clipboard = clipboard
    }

    func grab() async -> Result<String, GrabError> {
        if IsSecureEventInputEnabled() { return .failure(.secureInput) }
        guard AXIsProcessTrusted() else { return .failure(.noPermission) }

        // 辅助功能接口是同步 IPC，放到后台线程，避免目标 App 卡住时连累菜单栏
        switch await Task.detached(priority: .userInitiated, operation: { Self.selectedTextViaAccessibility() }).value {
        case .text(let text) where !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            return .success(text)
        case .text, .empty:
            // 读得到选区但为空：确实没选中。不再模拟 ⌘C——VS Code 等编辑器没选中时 ⌘C 会复制整行
            return .failure(.nothingSelected)
        case .unavailable:
            break
        }
        if let copied = await copyViaCommandC(), !copied.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .success(copied)
        }
        return .failure(.nothingSelected)
    }

    // MARK: - 辅助功能接口

    enum AXSelection { case text(String), empty, unavailable }

    nonisolated static func selectedTextViaAccessibility() -> AXSelection {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.25)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return .unavailable }
        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.25)

        // 密码框不取
        var role: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &role) == .success,
           (role as? String) == (kAXSecureTextFieldSubrole as String) { return .empty }

        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &value) == .success else {
            return .unavailable
        }
        guard let text = value as? String, !text.isEmpty else { return .empty }
        return .text(text)
    }

    // MARK: - 模拟 ⌘C

    /// 模拟 ⌘C 读取选中内容，然后把剪贴板恢复成原来的样子，且不进入剪贴板历史。
    private func copyViaCommandC() async -> String? {
        let pb = clipboard.pasteboard
        clipboard.pollNow()  // 先记下尚未轮询到的用户复制
        clipboard.isCaptureSuspended = true
        defer { clipboard.isCaptureSuspended = false }

        let original = pb.snapshot()
        let before = pb.changeCount
        Self.postCommandC()

        // 等目标 App 写入剪贴板（多数 App 在 50ms 内完成）
        var changed = false
        for _ in 0..<16 {
            try? await Task.sleep(nanoseconds: 25_000_000)
            if pb.changeCount != before { changed = true; break }
        }
        guard changed else {
            clipboard.noteSelfWrite(changeCount: pb.changeCount)
            return nil
        }
        // 有的 App 分两步写入，稍等一下再读
        try? await Task.sleep(nanoseconds: 20_000_000)
        let text = pb.pasteboard.string(forType: .string)
        let restored = pb.write(original)
        clipboard.noteSelfWrite(changeCount: restored)
        return text
    }

    static func postCommandC() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let keyCode = CGKeyCode(KeyCodes.c)
        let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
}
