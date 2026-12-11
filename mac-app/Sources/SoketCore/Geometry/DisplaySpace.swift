import CoreGraphics
import Foundation

/// 坐标系约定（全项目统一，所有换算只在这里做）：
///
/// - **CG 全局坐标**：点（point），原点在主显示器左上角，y 向下。
///   `CGDisplayBounds`、`SCDisplay.frame`、`SCWindow.frame`、`CGEvent.location` 都用它。
/// - **AppKit 全局坐标**：点，原点在主显示器左下角，y 向上。`NSScreen.frame`、`NSEvent.mouseLocation` 用它。
/// - **显示器本地坐标**：点，原点在该显示器左上角，y 向下。遮罩视图（isFlipped = true）、
///   选区、标注都使用它。
/// - **像素坐标**：截图 CGImage 的像素，原点左上角。= 本地坐标 × pixelScale。
public enum ScreenCoordinates {
    /// AppKit 全局点 → CG 全局点。`primaryHeight` 为主显示器（NSScreen.screens[0]）的高度。
    public static func cgPoint(fromAppKit p: CGPoint, primaryHeight: CGFloat) -> CGPoint {
        CGPoint(x: p.x, y: primaryHeight - p.y)
    }

    /// CG 全局点 → AppKit 全局点。
    public static func appKitPoint(fromCG p: CGPoint, primaryHeight: CGFloat) -> CGPoint {
        CGPoint(x: p.x, y: primaryHeight - p.y)
    }

    /// CG 全局矩形 → AppKit 全局矩形。
    public static func appKitRect(fromCG r: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    /// AppKit 全局矩形 → CG 全局矩形（公式与反向相同）。
    public static func cgRect(fromAppKit r: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }
}

/// 单个显示器的坐标空间。
public struct DisplaySpace: Equatable, Sendable {
    /// 显示器在 CG 全局坐标中的范围（点）。
    public let frameCG: CGRect
    /// 截图像素 / 点。Retina 下通常为 2。
    public let pixelScale: CGFloat

    public init(frameCG: CGRect, pixelScale: CGFloat) {
        self.frameCG = frameCG
        self.pixelScale = pixelScale > 0 ? pixelScale : 1
    }

    /// 由实际截图尺寸推算像素比例，比 backingScaleFactor 更可靠（缩放分辨率等情况）。
    public init(frameCG: CGRect, imagePixelWidth: Int) {
        let scale = frameCG.width > 0 ? CGFloat(imagePixelWidth) / frameCG.width : 1
        self.init(frameCG: frameCG, pixelScale: scale)
    }

    /// 本地坐标下的整个显示器范围。
    public var localBounds: CGRect {
        CGRect(origin: .zero, size: frameCG.size)
    }

    public func contains(globalCG p: CGPoint) -> Bool {
        frameCG.contains(p)
    }

    public func local(fromGlobalCG p: CGPoint) -> CGPoint {
        CGPoint(x: p.x - frameCG.minX, y: p.y - frameCG.minY)
    }

    public func globalCG(fromLocal p: CGPoint) -> CGPoint {
        CGPoint(x: p.x + frameCG.minX, y: p.y + frameCG.minY)
    }

    /// CG 全局矩形（例如窗口 frame）→ 本地矩形，并裁剪到本显示器。与显示器不相交时返回 nil。
    public func localClipped(fromGlobalCG r: CGRect) -> CGRect? {
        let clipped = r.intersection(frameCG)
        guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else { return nil }
        return clipped.offsetBy(dx: -frameCG.minX, dy: -frameCG.minY)
    }

    /// 本地点 → 像素坐标（取整到所在像素）。
    public func pixelPoint(fromLocal p: CGPoint) -> (x: Int, y: Int) {
        (Int((p.x * pixelScale).rounded(.down)), Int((p.y * pixelScale).rounded(.down)))
    }

    /// 本地矩形 → 像素矩形（四边分别四舍五入，保证整数像素）。
    public func pixelRect(fromLocal r: CGRect) -> CGRect {
        let minX = (r.minX * pixelScale).rounded()
        let minY = (r.minY * pixelScale).rounded()
        let maxX = (r.maxX * pixelScale).rounded()
        let maxY = (r.maxY * pixelScale).rounded()
        return CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }

    /// 像素矩形 → 本地矩形。
    public func localRect(fromPixel r: CGRect) -> CGRect {
        CGRect(x: r.minX / pixelScale, y: r.minY / pixelScale,
               width: r.width / pixelScale, height: r.height / pixelScale)
    }

    /// 将本地点对齐到设备像素网格。
    public func snap(_ v: CGFloat) -> CGFloat {
        (v * pixelScale).rounded() / pixelScale
    }

    /// 将本地矩形对齐到像素网格。
    public func snap(_ r: CGRect) -> CGRect {
        localRect(fromPixel: pixelRect(fromLocal: r))
    }

    /// 选区的像素尺寸（用于 W×H 标签）。
    public func pixelSize(ofLocal r: CGRect) -> (width: Int, height: Int) {
        let p = pixelRect(fromLocal: r)
        return (Int(p.width), Int(p.height))
    }
}

/// 在多个显示器中查找包含某个 CG 全局点的那个。
public func indexOfDisplay(containing p: CGPoint, in spaces: [DisplaySpace]) -> Int? {
    if let i = spaces.firstIndex(where: { $0.frameCG.contains(p) }) { return i }
    // 边缘（例如恰好在最右/最下边界）时，取最近的显示器
    var best: (Int, CGFloat)?
    for (i, s) in spaces.enumerated() {
        let dx = max(s.frameCG.minX - p.x, 0, p.x - s.frameCG.maxX)
        let dy = max(s.frameCG.minY - p.y, 0, p.y - s.frameCG.maxY)
        let d = dx * dx + dy * dy
        if best == nil || d < best!.1 { best = (i, d) }
    }
    return best?.0
}

/// 选出与矩形相交面积最大的显示器。
public func indexOfDisplay(bestMatching r: CGRect, in spaces: [DisplaySpace]) -> Int? {
    var best: (Int, CGFloat)?
    for (i, s) in spaces.enumerated() {
        let inter = r.intersection(s.frameCG)
        guard !inter.isNull else { continue }
        let area = inter.width * inter.height
        if area > 0, best == nil || area > best!.1 { best = (i, area) }
    }
    return best?.0
}
