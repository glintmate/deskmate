import AppKit
import ScreenCaptureKit
import SoketCore

/// 某个显示器的冻结截图。
struct DisplayCapture {
    let displayID: CGDirectDisplayID
    let space: DisplaySpace
    let image: CGImage
    let screen: NSScreen
}

/// 可高亮的窗口（CG 全局坐标）。
struct WindowCandidate {
    let windowID: CGWindowID
    let frameCG: CGRect
    let pid: pid_t
    let title: String?
}

struct CaptureSnapshot {
    let displays: [DisplayCapture]
    /// 最上层在前。
    let windows: [WindowCandidate]
    let frontmostPID: pid_t?
    let mouseCG: CGPoint
}

enum CaptureError: Error, LocalizedError {
    case permissionDenied
    case noDisplays
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied: return L("没有屏幕录制权限")
        case .noDisplays: return L("没有找到可截图的显示器")
        case .failed(let m): return m
        }
    }
}

/// 截图时不拍进去的本 App 窗口：只有取词高亮框、提示气泡这类临时的辅助窗口。
/// 设置、追问历史、剪贴板面板、翻译弹窗都是用户看得见的内容，照常拍进去。
@MainActor
enum CaptureExclusion {
    private static let windows = NSHashTable<NSWindow>.weakObjects()
    static func add(_ window: NSWindow) { windows.add(window) }
    static var windowIDs: Set<CGWindowID> {
        Set(windows.allObjects.filter(\.isVisible).map { CGWindowID($0.windowNumber) })
    }
}

@MainActor
enum ScreenCapturer {
    static func capture(frontmostPID: pid_t?, mouseCG: CGPoint) async throws -> CaptureSnapshot {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            if !CGPreflightScreenCaptureAccess() { throw CaptureError.permissionDenied }
            throw CaptureError.failed(L("获取屏幕内容失败：%@", error.localizedDescription))
        }

        let myPID = ProcessInfo.processInfo.processIdentifier
        // 屏幕上看到什么就拍什么（包括本 App 的设置、历史、剪贴板面板、翻译弹窗），只去掉临时的辅助窗口
        let hidden = CaptureExclusion.windowIDs
        let ownWindows = content.windows.filter { $0.owningApplication?.processID == myPID && hidden.contains($0.windowID) }

        var displays: [DisplayCapture] = []
        for display in content.displays {
            guard let screen = screen(for: display.displayID) else { continue }
            let frameCG = CGDisplayBounds(display.displayID)
            let filter = SCContentFilter(display: display, excludingWindows: ownWindows)
            let scale = CGFloat(filter.pointPixelScale > 0 ? filter.pointPixelScale : Float(screen.backingScaleFactor))

            let config = SCStreamConfiguration()
            config.width = Int((frameCG.width * scale).rounded())
            config.height = Int((frameCG.height * scale).rounded())
            config.showsCursor = false
            config.scalesToFit = false
            config.captureResolution = .best
            config.ignoreShadowsDisplay = false

            let image: CGImage
            do {
                image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            } catch {
                if !CGPreflightScreenCaptureAccess() { throw CaptureError.permissionDenied }
                throw CaptureError.failed(L("截图失败：%@", error.localizedDescription))
            }
            let space = DisplaySpace(frameCG: frameCG, imagePixelWidth: image.width)
            displays.append(DisplayCapture(displayID: display.displayID, space: space, image: image, screen: screen))
        }
        guard !displays.isEmpty else { throw CaptureError.noDisplays }

        return CaptureSnapshot(
            displays: displays,
            windows: orderedWindows(content.windows, excluding: hidden),
            frontmostPID: frontmostPID,
            mouseCG: mouseCG
        )
    }

    static func screen(for displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { s in
            (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }
    }

    /// SCShareableContent 不保证 z 序，用 CGWindowList（从前到后）排序。
    private static func orderedWindows(_ windows: [SCWindow], excluding hidden: Set<CGWindowID>) -> [WindowCandidate] {
        var zIndex: [CGWindowID: Int] = [:]
        var transparent: Set<CGWindowID> = []
        if let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for (i, w) in info.enumerated() {
                guard let num = w[kCGWindowNumber as String] as? NSNumber else { continue }
                let id = CGWindowID(num.uint32Value)
                zIndex[id] = i
                if let alpha = w[kCGWindowAlpha as String] as? NSNumber, alpha.doubleValue <= 0.01 {
                    transparent.insert(id)
                }
            }
        }
        let candidates = windows.filter { w in
            w.isOnScreen
                && w.windowLayer == 0
                && !hidden.contains(w.windowID)
                && w.frame.width >= 10 && w.frame.height >= 10
                && !transparent.contains(w.windowID)
        }
        let sorted = candidates.sorted { a, b in
            (zIndex[a.windowID] ?? Int.max) < (zIndex[b.windowID] ?? Int.max)
        }
        return sorted.map {
            WindowCandidate(windowID: $0.windowID, frameCG: $0.frame,
                            pid: $0.owningApplication?.processID ?? 0, title: $0.title)
        }
    }
}
