import AppKit

/// 菜单栏 App 平时不在程序坞、⌘Tab 里（LSUIElement / accessory）。
/// 打开设置、追问历史这类普通窗口时临时变成普通 App：程序坞有图标，⌘Tab 能切回来；
/// 这些窗口都关掉后再藏回菜单栏。
@MainActor
enum AppWindows {
    private final class Weak { weak var window: NSWindow?; init(_ w: NSWindow) { window = w } }
    private static var tracked: [Weak] = []
    private static var observers: [ObjectIdentifier: NSObjectProtocol] = [:]

    /// 窗口显示时调用（每次 show 都调用也没关系）。
    static func didShow(_ window: NSWindow) {
        tracked.removeAll { $0.window == nil }
        if !tracked.contains(where: { $0.window === window }) {
            tracked.append(Weak(window))
            let id = ObjectIdentifier(window)
            observers[id] = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
                // willClose 时窗口还算可见，等它真的关掉再判断
                DispatchQueue.main.async { MainActor.assumeIsolated { update() } }
            }
        }
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
            NSApp.applicationIconImage = appIcon
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 还有窗口开着（包括最小化到程序坞的）就保持普通 App，否则藏回菜单栏。
    static func update() {
        tracked.removeAll { $0.window == nil }
        let open = tracked.contains { $0.window.map { $0.isVisible || $0.isMiniaturized } ?? false }
        if !open, NSApp.activationPolicy() != .accessory {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    /// 点程序坞图标：把最近打开的窗口拿到前面。没有就返回 false。
    static func reopen() -> Bool {
        tracked.removeAll { $0.window == nil }
        guard let window = tracked.last(where: { $0.window.map { $0.isVisible || $0.isMiniaturized } ?? false })?.window else { return false }
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        return true
    }

    /// 没有 .icns 资源，用系统符号画一个程序坞图标。
    private static let appIcon: NSImage = {
        let size = NSSize(width: 512, height: 512)
        return NSImage(size: size, flipped: false) { rect in
            let inset = rect.insetBy(dx: 40, dy: 40)
            let path = NSBezierPath(roundedRect: inset, xRadius: 92, yRadius: 92)
            NSGradient(starting: NSColor(calibratedRed: 0.32, green: 0.45, blue: 0.98, alpha: 1),
                       ending: NSColor(calibratedRed: 0.20, green: 0.27, blue: 0.80, alpha: 1))?.draw(in: path, angle: -90)
            let config = NSImage.SymbolConfiguration(pointSize: 230, weight: .semibold)
                .applying(.init(paletteColors: [.white]))
            if let symbol = NSImage(systemSymbolName: "character.bubble.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(config) {
                let s = symbol.size
                symbol.draw(in: NSRect(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2, width: s.width, height: s.height))
            }
            return true
        }
    }()
}
