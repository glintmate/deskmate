import AppKit
import SoketCore
import ApplicationServices

/// 权限请求：只触发 macOS 系统自带的授权提示，不再弹出自定义说明窗口。
@MainActor
enum SystemPermission {
    /// 录屏权限。首次调用时系统会弹出授权提示，并把"我的工具"加入"录屏与系统录音"列表。
    static func requestScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
    }

    /// 辅助功能权限（用于自动粘贴）。系统会弹出提示，并把"我的工具"加入"辅助功能"列表。
    static func requestAccessibility() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }
}

@MainActor
enum ErrorAlert {
    static func showCaptureFailed(_ error: Error) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("截图失败")
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: L("好"))
        alert.runModal()
    }
}
