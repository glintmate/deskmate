import AppKit
import SoketCore

/// 在被取词的单词上画一个淡淡的高亮框，告诉用户"取的是这个词"。不接收鼠标。
@MainActor
final class WordHighlighter {
    private lazy var panel: NSPanel = {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue - 1)  // 比弹窗低一层：重叠时弹窗盖住高亮框
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        let view = NSView()
        view.wantsLayer = true
        view.layer?.cornerRadius = 4
        view.layer?.borderWidth = 1.5
        p.contentView = view
        CaptureExclusion.add(p)
        return p
    }()

    var windowNumber: Int? { panel.isVisible ? panel.windowNumber : nil }

    func show(_ rect: CGRect) {
        let frame = rect.insetBy(dx: -3, dy: -2)
        panel.setFrame(frame, display: false)
        let layer = panel.contentView?.layer
        layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.8).cgColor
        layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor
        panel.orderFrontRegardless()
    }

    func hide() {
        panel.orderOut(nil)
    }
}

/// 悬停取词：按住设定的修饰键、鼠标停稳后取词并弹出翻译；松开后鼠标离开单词和弹窗就关闭。
///
/// 需要"辅助功能"权限（全局鼠标移动事件）。
@MainActor
final class HoverLookupMonitor {
    /// 鼠标停稳后回调（AppKit 坐标）。
    var onDwell: ((NSPoint) -> Void)?
    /// 鼠标移动时回调，用于判断是否关闭悬停弹窗：(鼠标位置, 修饰键是否按着)
    var onMove: ((NSPoint, Bool) -> Void)?

    private(set) var modifier: HoverModifier = .off
    private var monitors: [Any] = []
    private var dwellTimer: Timer?
    private var modifierHeld = false
    private var lastDwellPoint: NSPoint?

    func start(modifier: HoverModifier) {
        stop()
        self.modifier = modifier
        guard modifier != .off else { return }
        let handler: (NSEvent) -> Void = { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .flagsChanged, .leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel]
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handler) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { handler($0); return $0 }) { monitors.append(m) }
    }

    func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        cancelDwell()
        modifierHeld = false
    }

    private func handle(_ event: NSEvent) {
        switch event.type {
        case .flagsChanged:
            let held = modifier.isExclusivelyHeld(cocoaFlags: event.modifierFlags.rawValue)
            if held != modifierHeld {
                modifierHeld = held
                lastDwellPoint = nil
                held ? scheduleDwell() : cancelDwell()
            }
            onMove?(NSEvent.mouseLocation, modifierHeld)
        case .mouseMoved:
            let p = NSEvent.mouseLocation
            if modifierHeld { scheduleDwell() }
            onMove?(p, modifierHeld)
        default:
            // 点击、打字、滚动：取消正在等待的取词
            cancelDwell()
        }
    }

    private func scheduleDwell() {
        dwellTimer?.invalidate()
        let timer = Timer(timeInterval: HoverPolicy.dwell, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.modifierHeld else { return }
                let p = NSEvent.mouseLocation
                // 同一位置不重复取词
                if let last = self.lastDwellPoint, hypot(last.x - p.x, last.y - p.y) < 2 { return }
                self.lastDwellPoint = p
                self.onDwell?(p)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        dwellTimer = timer
    }

    private func cancelDwell() {
        dwellTimer?.invalidate()
        dwellTimer = nil
    }
}
