import AppKit
import ApplicationServices
import SoketCore

/// 监听"连按两次某个修饰键"。
///
/// Carbon 的 RegisterEventHotKey 不支持只按修饰键，所以这里用 NSEvent 全局监听 flagsChanged。
/// 全局监听需要"辅助功能"权限（自动粘贴也要这个权限）；没授权时每隔几秒检查一次，授权后自动生效。
@MainActor
final class ModifierTapMonitor {
    var onDoubleTap: (() -> Void)?

    private(set) var key: TapModifierKey = .off
    private var detector = ModifierDoubleTapDetector()
    private var monitors: [Any] = []
    private var trustTimer: Timer?
    private var installedWhileTrusted = false

    /// 设置要监听的键；`.off` 停止监听。
    func start(key: TapModifierKey) {
        self.key = key
        stop()
        guard key != .off else { return }
        install()
        if !AXIsProcessTrusted() {
            SystemPermission.requestAccessibility()
            // 授权后重新安装一次监听，确保事件开始送达
            let timer = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, AXIsProcessTrusted(), !self.installedWhileTrusted else { return }
                    self.removeMonitors()
                    self.install()
                    self.trustTimer?.invalidate()
                    self.trustTimer = nil
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            trustTimer = timer
        }
    }

    func stop() {
        trustTimer?.invalidate()
        trustTimer = nil
        removeMonitors()
    }

    private func removeMonitors() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        detector.reset()
    }

    private func install() {
        installedWhileTrusted = AXIsProcessTrusted()
        let interrupting: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]

        // 全局监听：其他 App 在前台时
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.handleFlags(event) }
        }) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: interrupting, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.interrupt() }
        }) { monitors.append(m) }

        // 本地监听：本 App 的窗口（翻译弹窗、设置）是 key window 时，全局监听收不到
        if let m = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.handleFlags(event) }
            return event
        }) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: interrupting, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.interrupt() }
            return event
        }) { monitors.append(m) }
    }

    private func interrupt() {
        _ = detector.handle(.interrupt)
    }

    private func handleFlags(_ event: NSEvent) {
        guard let keyCode = key.keyCode else { return }
        guard event.keyCode == keyCode else {
            // 其他修饰键（含另一侧同类键、Caps Lock、Fn）变化都算打断
            interrupt()
            return
        }
        let raw = event.modifierFlags.rawValue
        // 同时按着其他修饰键（如 ⌘⌃）不算
        let others = (CocoaModifier.command | CocoaModifier.option | CocoaModifier.shift | CocoaModifier.control) & ~key.familyMask
        if raw & others != 0 {
            interrupt()
            return
        }
        let isDown = raw & key.deviceMask != 0
        let t = event.timestamp
        if detector.handle(isDown ? .targetDown(t) : .targetUp(t)) {
            onDoubleTap?()
        }
    }
}
