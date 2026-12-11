import CoreGraphics
import Foundation

public struct RGBAColor: Equatable, Hashable, Sendable {
    public var r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat
    public init(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) {
        self.r = r; self.g = g; self.b = b; self.a = a
    }

    public static let red = RGBAColor(0.96, 0.23, 0.21)
    public static let yellow = RGBAColor(1.0, 0.80, 0.0)
    public static let green = RGBAColor(0.16, 0.75, 0.33)
    public static let blue = RGBAColor(0.13, 0.52, 1.0)
    public static let white = RGBAColor(1, 1, 1)
    public static let black = RGBAColor(0, 0, 0)

    /// 亮色（用于决定序号圆圈里的文字用黑还是白）。
    public var isLight: Bool { (0.299 * r + 0.587 * g + 0.114 * b) > 0.6 }
}

public enum AnnotationTool: String, CaseIterable, Sendable {
    case rectangle, ellipse, arrow, pen, text, mosaic, number
}

public enum StrokeSize: Int, CaseIterable, Sendable {
    case thin, medium, thick

    public var lineWidth: CGFloat { [2, 4, 6][rawValue] }
    public var fontSize: CGFloat { [16, 22, 32][rawValue] }
    public var numberDiameter: CGFloat { [22, 28, 36][rawValue] }
    public var mosaicBrush: CGFloat { [14, 26, 42][rawValue] }
}

public enum AnnotationShape: Equatable, Sendable {
    case rectangle(CGRect)
    case ellipse(CGRect)
    case arrow(from: CGPoint, to: CGPoint)
    case pen([CGPoint])
    /// origin 为文字左上角；size 由 App 在提交时测量后写入（Core 不依赖 AppKit 排版）。
    case text(String, origin: CGPoint, fontSize: CGFloat, size: CGSize)
    case mosaic([CGPoint])
    case number(Int, center: CGPoint, diameter: CGFloat)
}

/// 一个矢量标注。坐标为显示器本地坐标（点，y 向下）；导出时再平移到选区坐标并按像素比例放大。
public struct Annotation: Equatable, Identifiable, Sendable {
    public let id: UUID
    public var shape: AnnotationShape
    public var color: RGBAColor
    /// 线宽（mosaic 时为笔刷直径）。
    public var width: CGFloat

    public init(id: UUID = UUID(), shape: AnnotationShape, color: RGBAColor, width: CGFloat) {
        self.id = id; self.shape = shape; self.color = color; self.width = width
    }

    public var tool: AnnotationTool {
        switch shape {
        case .rectangle: return .rectangle
        case .ellipse: return .ellipse
        case .arrow: return .arrow
        case .pen: return .pen
        case .text: return .text
        case .mosaic: return .mosaic
        case .number: return .number
        }
    }

    /// 平移后的副本。
    public func offsetBy(dx: CGFloat, dy: CGFloat) -> Annotation {
        var copy = self
        func mv(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x + dx, y: p.y + dy) }
        switch shape {
        case .rectangle(let r): copy.shape = .rectangle(r.offsetBy(dx: dx, dy: dy))
        case .ellipse(let r): copy.shape = .ellipse(r.offsetBy(dx: dx, dy: dy))
        case .arrow(let a, let b): copy.shape = .arrow(from: mv(a), to: mv(b))
        case .pen(let pts): copy.shape = .pen(pts.map(mv))
        case .text(let s, let o, let f, let size): copy.shape = .text(s, origin: mv(o), fontSize: f, size: size)
        case .mosaic(let pts): copy.shape = .mosaic(pts.map(mv))
        case .number(let n, let c, let d): copy.shape = .number(n, center: mv(c), diameter: d)
        }
        return copy
    }

    /// 包围盒（含线宽）。
    public var bounds: CGRect {
        let pad = width / 2 + 2
        switch shape {
        case .rectangle(let r), .ellipse(let r):
            return r.insetBy(dx: -pad, dy: -pad)
        case .arrow(let a, let b):
            let head = ArrowGeometry.headLength(lineWidth: width)
            return SelectionGeometry.rect(from: a, to: b).insetBy(dx: -head, dy: -head)
        case .pen(let pts), .mosaic(let pts):
            return Self.boundingBox(pts).insetBy(dx: -pad, dy: -pad)
        case .text(_, let o, _, let size):
            return CGRect(origin: o, size: size)
        case .number(_, let c, let d):
            return CGRect(x: c.x - d / 2, y: c.y - d / 2, width: d, height: d)
        }
    }

    /// 命中测试：点是否"落在"标注上。
    public func hitTest(_ p: CGPoint, tolerance: CGFloat = 6) -> Bool {
        let tol = max(tolerance, width / 2 + 3)
        switch shape {
        case .rectangle(let r):
            let outer = r.insetBy(dx: -tol, dy: -tol)
            let inner = r.insetBy(dx: tol, dy: tol)
            return outer.contains(p) && (inner.isNull || inner.isEmpty || !inner.contains(p))
        case .ellipse(let r):
            let a = r.width / 2, b = r.height / 2
            guard a > 0, b > 0 else { return false }
            let nx = (p.x - r.midX) / a, ny = (p.y - r.midY) / b
            let d = (nx * nx + ny * ny).squareRoot()
            return abs(d - 1) * min(a, b) <= tol
        case .arrow(let a, let b):
            return Self.distance(p, segmentFrom: a, to: b) <= tol
        case .pen(let pts), .mosaic(let pts):
            let t = (tool == .mosaic) ? max(tol, width / 2) : tol
            if pts.count == 1 { return hypot(p.x - pts[0].x, p.y - pts[0].y) <= t }
            for i in 1..<max(pts.count, 1) where Self.distance(p, segmentFrom: pts[i - 1], to: pts[i]) <= t {
                return true
            }
            return false
        case .text(_, let o, _, let size):
            return CGRect(origin: o, size: size).insetBy(dx: -4, dy: -4).contains(p)
        case .number(_, let c, let d):
            return hypot(p.x - c.x, p.y - c.y) <= d / 2 + 2
        }
    }

    public static func boundingBox(_ pts: [CGPoint]) -> CGRect {
        guard let f = pts.first else { return .null }
        var minX = f.x, minY = f.y, maxX = f.x, maxY = f.y
        for p in pts {
            minX = min(minX, p.x); minY = min(minY, p.y)
            maxX = max(maxX, p.x); maxY = max(maxY, p.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    public static func distance(_ p: CGPoint, segmentFrom a: CGPoint, to b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let len2 = dx * dx + dy * dy
        if len2 == 0 { return hypot(p.x - a.x, p.y - a.y) }
        var t = ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2
        t = min(max(t, 0), 1)
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }
}

public enum ArrowGeometry {
    public static func headLength(lineWidth: CGFloat) -> CGFloat { max(12, lineWidth * 4) }

    /// 返回箭杆终点（缩进到箭头底部）与箭头三角形三个顶点。
    public static func geometry(from a: CGPoint, to b: CGPoint, lineWidth: CGFloat)
        -> (shaftEnd: CGPoint, head: [CGPoint])
    {
        let len = hypot(b.x - a.x, b.y - a.y)
        guard len > 0.5 else { return (b, []) }
        let ux = (b.x - a.x) / len, uy = (b.y - a.y) / len
        let headLen = min(headLength(lineWidth: lineWidth), len)
        let halfW = headLen * 0.5
        let base = CGPoint(x: b.x - ux * headLen, y: b.y - uy * headLen)
        let left = CGPoint(x: base.x - uy * halfW, y: base.y + ux * halfW)
        let right = CGPoint(x: base.x + uy * halfW, y: base.y - ux * halfW)
        let shaftEnd = CGPoint(x: b.x - ux * headLen * 0.7, y: b.y - uy * headLen * 0.7)
        return (shaftEnd, [b, left, right])
    }
}

/// 标注列表 + 撤销/重做（快照式，标注是值类型，开销很小）。
public struct AnnotationHistory: Sendable {
    public private(set) var items: [Annotation] = []
    private var undoStack: [[Annotation]] = []
    private var redoStack: [[Annotation]] = []

    public init(items: [Annotation] = []) { self.items = items }

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

    /// 以一个可撤销步骤替换整个列表。
    public mutating func commit(_ newItems: [Annotation]) {
        guard newItems != items else { return }
        undoStack.append(items)
        redoStack.removeAll()
        items = newItems
    }

    public mutating func append(_ a: Annotation) {
        commit(items + [a])
    }

    public mutating func undo() {
        guard let prev = undoStack.popLast() else { return }
        redoStack.append(items)
        items = prev
    }

    public mutating func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(items)
        items = next
    }

    public mutating func reset() {
        items = []; undoStack = []; redoStack = []
    }

    /// 某工具下最上层的命中标注索引。
    public func topmostIndex(at p: CGPoint, tool: AnnotationTool?) -> Int? {
        for i in items.indices.reversed() {
            let a = items[i]
            if let tool, a.tool != tool { continue }
            if a.hitTest(p) { return i }
        }
        return nil
    }

    /// 下一个序号 = 现有最大序号 + 1。
    public var nextNumber: Int {
        var maxN = 0
        for a in items { if case .number(let n, _, _) = a.shape { maxN = max(maxN, n) } }
        return maxN + 1
    }
}
