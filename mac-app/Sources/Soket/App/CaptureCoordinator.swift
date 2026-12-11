import AppKit
import SoketCore

/// 串起"截图 → 遮罩编辑 → 输出（复制/保存/识别文字）"整个流程。
@MainActor
final class CaptureCoordinator {
    private var isBusy = false
    private var overlay: OverlayController?
    private var textControllers: [TextRecognitionController] = []

    func start(_ action: HotkeyAction, delay: TimeInterval = 0) {
        guard action.isScreenshot, !isBusy else { return }
        isBusy = true

        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                MainActor.assumeIsolated { self?.captureNow(action) }
            }
        } else {
            captureNow(action)
        }
    }

    /// 倒数几秒再截图：给用户时间打开菜单、右键菜单、下拉框这类一按键就会关掉的弹出内容。
    /// 倒数提示本身不会被拍进去（CaptureExclusion）。
    func startCountdown(_ action: HotkeyAction, seconds: Int = 3) {
        guard action.isScreenshot, !isBusy else { return }
        isBusy = true
        countdown(seconds, action)
    }

    private func countdown(_ remaining: Int, _ action: HotkeyAction) {
        guard remaining > 0 else {
            captureNow(action)
            return
        }
        HUDToast.shared.show(L("%@ 秒后截图，现在打开要截的菜单或弹窗", "\(remaining)"), duration: 0.9)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            MainActor.assumeIsolated { self?.countdown(remaining - 1, action) }
        }
    }

    private func captureNow(_ action: HotkeyAction) {
        // 必须在激活本 App 之前读取前台应用和鼠标位置
        let myPID = ProcessInfo.processInfo.processIdentifier
        var frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if frontPID == myPID { frontPID = nil }
        let mouseCG = CGEvent(source: nil)?.location
            ?? ScreenCoordinates.cgPoint(fromAppKit: NSEvent.mouseLocation,
                                         primaryHeight: NSScreen.screens.first?.frame.height ?? 0)

        Task { @MainActor in
            do {
                let snapshot = try await ScreenCapturer.capture(frontmostPID: frontPID, mouseCG: mouseCG)
                self.presentOverlay(snapshot: snapshot, action: action)
            } catch CaptureError.permissionDenied {
                self.isBusy = false
                SystemPermission.requestScreenRecording()
            } catch {
                self.isBusy = false
                ErrorAlert.showCaptureFailed(error)
            }
        }
    }

    private func presentOverlay(snapshot: CaptureSnapshot, action: HotkeyAction) {
        let controller = OverlayController(snapshot: snapshot, mode: action)
        controller.onFinish = { [weak self] result in
            guard let self else { return }
            self.overlay = nil
            self.isBusy = false
            switch result {
            case .recognizeText(let image):
                self.presentTextRecognition(image: image)
            default:
                break
            }
        }
        overlay = controller
        controller.show()
    }

    private func presentTextRecognition(image: CGImage) {
        let c = TextRecognitionController(image: image)
        c.onClose = { [weak self, weak c] in
            self?.textControllers.removeAll { $0 === c }
        }
        textControllers.append(c)
        c.present()
    }
}
