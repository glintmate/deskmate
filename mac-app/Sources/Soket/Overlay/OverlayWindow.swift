import AppKit

/// 覆盖整个显示器的无边框窗口。
@MainActor
final class OverlayWindow: NSWindow {
    init(screen: NSScreen) {
        super.init(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = true
        backgroundColor = .black
        hasShadow = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        acceptsMouseMovedEvents = true
        isMovable = false
        ignoresMouseEvents = false
        setFrame(screen.frame, display: false)
    }

    /// 不让系统把窗口挤到菜单栏下方。
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// y 向下的容器视图。
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
