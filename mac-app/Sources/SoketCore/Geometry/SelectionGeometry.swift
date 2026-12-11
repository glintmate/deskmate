import CoreGraphics
import Foundation

/// 选区 8 个缩放手柄。坐标系为 y 向下的本地坐标。
public enum ResizeHandle: CaseIterable, Sendable {
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left

    public func point(in r: CGRect) -> CGPoint {
        switch self {
        case .topLeft: return CGPoint(x: r.minX, y: r.minY)
        case .top: return CGPoint(x: r.midX, y: r.minY)
        case .topRight: return CGPoint(x: r.maxX, y: r.minY)
        case .right: return CGPoint(x: r.maxX, y: r.midY)
        case .bottomRight: return CGPoint(x: r.maxX, y: r.maxY)
        case .bottom: return CGPoint(x: r.midX, y: r.maxY)
        case .bottomLeft: return CGPoint(x: r.minX, y: r.maxY)
        case .left: return CGPoint(x: r.minX, y: r.midY)
        }
    }
}

public enum SelectionGeometry {
    /// 两点确定的规范化矩形。
    public static func rect(from a: CGPoint, to b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    public static func clamp(_ p: CGPoint, to bounds: CGRect) -> CGPoint {
        CGPoint(x: min(max(p.x, bounds.minX), bounds.maxX), y: min(max(p.y, bounds.minY), bounds.maxY))
    }

    /// 命中测试手柄（容差为半径）。
    public static func handle(at p: CGPoint, in r: CGRect, tolerance: CGFloat = 6) -> ResizeHandle? {
        // 选区太小时优先角点
        for h in ResizeHandle.allCases {
            let hp = h.point(in: r)
            if abs(hp.x - p.x) <= tolerance && abs(hp.y - p.y) <= tolerance { return h }
        }
        return nil
    }

    /// 平移选区并保持在 bounds 内。
    public static func move(_ r: CGRect, by d: CGSize, within bounds: CGRect) -> CGRect {
        var x = r.minX + d.width
        var y = r.minY + d.height
        x = min(max(x, bounds.minX), bounds.maxX - r.width)
        y = min(max(y, bounds.minY), bounds.maxY - r.height)
        return CGRect(x: x, y: y, width: r.width, height: r.height)
    }

    /// 拖动某个手柄后的选区。允许越过对边（自动规范化），结果裁剪到 bounds。
    public static func resize(_ r: CGRect, handle: ResizeHandle, to rawPoint: CGPoint, within bounds: CGRect) -> CGRect {
        let p = clamp(rawPoint, to: bounds)
        var minX = r.minX, minY = r.minY, maxX = r.maxX, maxY = r.maxY
        switch handle {
        case .topLeft: minX = p.x; minY = p.y
        case .top: minY = p.y
        case .topRight: maxX = p.x; minY = p.y
        case .right: maxX = p.x
        case .bottomRight: maxX = p.x; maxY = p.y
        case .bottom: maxY = p.y
        case .bottomLeft: minX = p.x; maxY = p.y
        case .left: minX = p.x
        }
        return rect(from: CGPoint(x: minX, y: minY), to: CGPoint(x: maxX, y: maxY))
    }

    /// 工具栏位置：优先放在选区下方右对齐；下方放不下放上方；都放不下则放在选区内部底部。
    public static func toolbarFrame(size: CGSize, selection s: CGRect, bounds: CGRect, gap: CGFloat = 8) -> CGRect {
        var x = s.maxX - size.width
        x = min(max(x, bounds.minX + 4), bounds.maxX - size.width - 4)
        let y: CGFloat
        if s.maxY + gap + size.height <= bounds.maxY - 4 {
            y = s.maxY + gap
        } else if s.minY - gap - size.height >= bounds.minY + 4 {
            y = s.minY - gap - size.height
        } else {
            y = max(bounds.minY + 4, s.maxY - gap - size.height)
        }
        return CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    /// 尺寸标签位置：选区左上角上方；没空间则放在选区内部左上角。
    public static func sizeLabelFrame(size: CGSize, selection s: CGRect, bounds: CGRect, gap: CGFloat = 4) -> CGRect {
        var x = s.minX
        x = min(max(x, bounds.minX + 2), bounds.maxX - size.width - 2)
        var y = s.minY - gap - size.height
        if y < bounds.minY + 2 { y = s.minY + gap }
        return CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    /// 放大镜位置：光标右下方，超出边界时翻转到另一侧。
    public static func loupeFrame(size: CGSize, cursor c: CGPoint, bounds: CGRect, offset: CGFloat = 20) -> CGRect {
        var x = c.x + offset
        var y = c.y + offset
        if x + size.width > bounds.maxX { x = c.x - offset - size.width }
        if y + size.height > bounds.maxY { y = c.y - offset - size.height }
        x = max(bounds.minX, x)
        y = max(bounds.minY, y)
        return CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    /// 在按 z 序（最上层在前）排列的矩形中，找光标下的第一个。
    public static func topmostRect(containing p: CGPoint, in rects: [CGRect]) -> CGRect? {
        rects.first(where: { $0.contains(p) })
    }
}

public enum PanelPlacement {
    /// 在 AppKit 坐标（y 向上）中把面板放在光标附近：面板左上角靠近光标右下方，放不下时翻到另一侧，
    /// 最终夹在屏幕可见区域内。
    public static func frameNearCursor(size: CGSize, cursor: CGPoint, visibleFrame vf: CGRect, offset: CGFloat = 8) -> CGRect {
        var x = cursor.x + offset
        var y = cursor.y - offset - size.height
        if x + size.width > vf.maxX { x = cursor.x - offset - size.width }
        if y < vf.minY { y = cursor.y + offset }
        x = min(max(x, vf.minX), vf.maxX - size.width)
        y = min(max(y, vf.minY), vf.maxY - size.height)
        // 面板比可见区域还大时贴左上
        if size.width > vf.width { x = vf.minX }
        if size.height > vf.height { y = vf.maxY - size.height }
        return CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    /// 把面板放在一个矩形（比如被取词的单词）正下方、左边对齐；下方放不下时放到上方。AppKit 坐标。
    public static func frameBelow(_ anchor: CGRect, size: CGSize, visibleFrame vf: CGRect, gap: CGFloat = 6) -> CGRect {
        var x = anchor.minX
        var y = anchor.minY - gap - size.height
        if y < vf.minY { y = anchor.maxY + gap }
        x = min(max(x, vf.minX), vf.maxX - size.width)
        y = min(max(y, vf.minY), vf.maxY - size.height)
        return CGRect(x: x, y: y, width: size.width, height: size.height)
    }
}
