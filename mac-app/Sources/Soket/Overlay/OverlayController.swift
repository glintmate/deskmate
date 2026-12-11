import AppKit
import SoketCore

enum OverlayResult {
    case cancelled
    case copied
    case saved
    case recognizeText(image: CGImage)
}

enum OutputAction {
    case copy, save, ocr
}

/// 管理一次截图会话：每个显示器一个遮罩窗口，协调选区只存在于一个显示器上。
@MainActor
final class OverlayController {
    let snapshot: CaptureSnapshot
    let mode: HotkeyAction
    var onFinish: ((OverlayResult) -> Void)?

    private var windows: [OverlayWindow] = []
    private(set) var views: [OverlayView] = []
    private var finished = false

    init(snapshot: CaptureSnapshot, mode: HotkeyAction) {
        self.snapshot = snapshot
        self.mode = mode
    }

    func show() {
        let spaces = snapshot.displays.map(\.space)
        let mouseIndex = indexOfDisplay(containing: snapshot.mouseCG, in: spaces) ?? 0

        for capture in snapshot.displays {
            let window = OverlayWindow(screen: capture.screen)
            let container = FlippedView(frame: NSRect(origin: .zero, size: capture.screen.frame.size))
            container.autoresizingMask = [.width, .height]
            container.wantsLayer = true

            // 冻结的截图放在底层 layer 上，遮罩视图只绘制暗层/选区/标注
            let imageView = FrozenImageView(frame: container.bounds, image: capture.image, scale: capture.space.pixelScale)
            imageView.autoresizingMask = [.width, .height]
            container.addSubview(imageView)

            let rects = snapshot.windows.compactMap { capture.space.localClipped(fromGlobalCG: $0.frameCG) }
            let view = OverlayView(frame: container.bounds, capture: capture, windowRects: rects)
            view.autoresizingMask = [.width, .height]
            view.controller = self
            container.addSubview(view)

            window.contentView = container
            windows.append(window)
            views.append(view)
        }

        NSApp.activate(ignoringOtherApps: true)
        for w in windows { w.orderFrontRegardless() }
        let keyIndex = min(mouseIndex, windows.count - 1)
        windows[keyIndex].makeKeyAndOrderFront(nil)
        windows[keyIndex].makeFirstResponder(views[keyIndex])

        let mouseLocal = snapshot.displays[keyIndex].space.local(fromGlobalCG: snapshot.mouseCG)
        switch mode {
        case .region, .clipboardHistory:
            views[keyIndex].beginSelecting(pointer: mouseLocal)
        case .fullscreen:
            views[keyIndex].enterEditing(selection: views[keyIndex].bounds)
        case .window:
            if let found = frontmostWindowRect() {
                let (idx, rect) = found
                windows[idx].makeKeyAndOrderFront(nil)
                windows[idx].makeFirstResponder(views[idx])
                views[idx].enterEditing(selection: rect)
            } else {
                views[keyIndex].beginSelecting(pointer: mouseLocal)
            }
        }
    }

    /// 前台应用最上层窗口所在的显示器索引与本地矩形。
    private func frontmostWindowRect() -> (Int, CGRect)? {
        guard let pid = snapshot.frontmostPID,
              let win = snapshot.windows.first(where: { $0.pid == pid }) else { return nil }
        let spaces = snapshot.displays.map(\.space)
        guard let idx = indexOfDisplay(bestMatching: win.frameCG, in: spaces),
              let local = spaces[idx].localClipped(fromGlobalCG: win.frameCG) else { return nil }
        return (idx, spaces[idx].snap(local))
    }

    // MARK: - 视图间协调

    var editingView: OverlayView? { views.first { $0.phase == .editing } }

    /// 鼠标进入某个显示器：其它显示器清除悬停高亮和放大镜。
    func pointerMoved(in view: OverlayView) {
        for v in views where v !== view { v.clearPointer() }
    }

    func viewEnteredEditing(_ view: OverlayView) {
        for v in views where v !== view { v.setInactive() }
    }

    func resetAllToSelecting() {
        for v in views { v.resetToSelecting() }
    }

    func makeKey(_ view: OverlayView) {
        guard let w = view.window, !w.isKeyWindow else { return }
        w.makeKey()
    }

    /// 全局按键处理。返回 true 表示已处理。
    func handleKeyDown(_ event: NSEvent) -> Bool {
        if event.keyCode == UInt16(KeyCodes.escape) {
            if let v = views.first(where: { $0.isEditingText }) {
                v.commitText()
            } else {
                cancel()
            }
            return true
        }
        return editingView?.handleEditingKey(event) ?? false
    }

    // MARK: - 结束

    func cancel() {
        close(result: .cancelled)
    }

    func output(_ action: OutputAction, from view: OverlayView) {
        guard !finished else { return }
        view.commitText()
        guard let image = view.renderOutput() else {
            NSSound.beep()
            return
        }
        guard let png = ImageExporter.pngData(image, pixelScale: view.capture.space.pixelScale) else {
            NSSound.beep()
            return
        }
        switch action {
        case .copy:
            ImageExporter.copyToPasteboard(png: png, image: image)
            close(result: .copied)
        case .save:
            for w in windows { w.orderOut(nil) }
            if ImageExporter.runSavePanel(png: png) {
                close(result: .saved)
            } else {
                // 取消保存：回到编辑状态
                NSApp.activate(ignoringOtherApps: true)
                for w in windows { w.orderFrontRegardless() }
                view.window?.makeKeyAndOrderFront(nil)
                view.window?.makeFirstResponder(view)
            }
        case .ocr:
            // 识别带标注的最终图片：打了马赛克的内容不会被识别出来
            close(result: .recognizeText(image: image))
        }
    }

    private func close(result: OverlayResult) {
        guard !finished else { return }
        finished = true
        for v in views { v.teardown() }
        for w in windows { w.orderOut(nil) }
        NSCursor.arrow.set()
        let ws = windows
        windows = []
        // 在下一轮 runloop 释放窗口，避免在其事件处理过程中销毁
        DispatchQueue.main.async {
            for w in ws { w.close() }
        }
        onFinish?(result)
    }
}

/// 冻结截图背景。自身有独立的 layer 缓存，只绘制一次；上层遮罩视图重绘不会触发它重绘。
final class FrozenImageView: NSView {
    private let image: CGImage

    init(frame: NSRect, image: CGImage, scale: CGFloat) {
        self.image = image
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.interpolationQuality = .high
        Drawing.drawImageTopLeft(ctx, image, in: bounds)
    }
}
