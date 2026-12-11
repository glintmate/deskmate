import Foundation

/// 在截图里找鼠标所在的表格单元格边框（Excel、Numbers、网页表格等）。
///
/// 表格线的特点是"又长又细"：
/// - 长：连续长度远超一行文字的高度（文字笔画最长也就一个字高）
/// - 细：和左右（或上下）几个像素外的颜色都不同（大片底色，比如选中区域的浅色填充，两侧颜色一样）
///
/// 从鼠标出发向四个方向扫描，找到的第一条线就是单元格的边。某一边找不到时为 nil（截图区域内没有边）。
public struct GridDetector {
    /// 灰度像素，行优先，第 0 行在最上面。
    public let pixels: [UInt8]
    public let width: Int
    public let height: Int
    /// 和两侧像素的亮度差门槛（见 `stands(out:)`）。浅灰表格线（#D4D4D4 对白底）差约 43。
    public var contrast = 14
    /// 两侧对比点离线的距离（像素）：要大于线的粗细。
    public var sideOffset = 6
    /// 连续长度里允许的小断点（抗锯齿、和文字相交）。
    public var maxGap = 2

    public init(pixels: [UInt8], width: Int, height: Int) {
        self.pixels = pixels
        self.width = width
        self.height = height
    }

    public struct Cell: Equatable, Sendable {
        public var left: Int?
        public var right: Int?
        public var top: Int?
        public var bottom: Int?
        public init(left: Int? = nil, right: Int? = nil, top: Int? = nil, bottom: Int? = nil) {
            self.left = left; self.right = right; self.top = top; self.bottom = bottom
        }
        /// 至少找到一对相对的边才算在表格里。
        public var isTable: Bool { (left != nil && right != nil) || (top != nil && bottom != nil) }
    }

    /// 鼠标 (x, y)（像素，y 向下）所在单元格。`minRun`：线至少多长（像素），一般取行高的 1.6 倍。
    public func cell(atX x: Int, y: Int, minRun: Int) -> Cell {
        guard x >= 0, x < width, y >= 0, y < height else { return Cell() }
        var c = Cell()
        c.left = stride(from: x - 1, through: 0, by: -1).first { isVerticalLine(atX: $0, y: y, minRun: minRun) }
        c.right = stride(from: x + 1, to: width, by: 1).first { isVerticalLine(atX: $0, y: y, minRun: minRun) }
        c.top = stride(from: y - 1, through: 0, by: -1).first { isHorizontalLine(atX: x, y: $0, minRun: minRun) }
        c.bottom = stride(from: y + 1, to: height, by: 1).first { isHorizontalLine(atX: x, y: $0, minRun: minRun) }
        return c
    }

    @inline(__always) private func lum(_ x: Int, _ y: Int) -> Int { Int(pixels[y * width + x]) }

    /// (x, y) 是不是竖线上的点：和左右两侧都有明显亮度差。
    private func isVerticalLinePixel(_ x: Int, _ y: Int) -> Bool {
        let v = lum(x, y)
        let l = x - sideOffset >= 0 ? lum(x - sideOffset, y) : nil
        let r = x + sideOffset < width ? lum(x + sideOffset, y) : nil
        return Self.stands(out: v, from: l, r, contrast: contrast)
    }

    private func isHorizontalLinePixel(_ x: Int, _ y: Int) -> Bool {
        let v = lum(x, y)
        let t = y - sideOffset >= 0 ? lum(x, y - sideOffset) : nil
        let b = y + sideOffset < height ? lum(x, y + sideOffset) : nil
        return Self.stands(out: v, from: t, b, contrast: contrast)
    }

    /// 线上的点：和一侧亮度差明显（> contrast），和另一侧也有差（> contrast/2）。
    /// 线挨着浅色填充的格子时，和填充那侧只差十几个灰度，所以另一侧放宽；大片同色填充和两侧都没差，排除。
    private static func stands(out v: Int, from a: Int?, _ b: Int?, contrast: Int) -> Bool {
        let diffs = [a, b].compactMap { $0 }.map { abs(v - $0) }
        guard let hi = diffs.max(), let lo = diffs.min() else { return false }
        return hi > contrast && lo > contrast / 2
    }

    func isVerticalLine(atX x: Int, y: Int, minRun: Int) -> Bool {
        guard isVerticalLinePixel(x, y) else { return false }
        return run(from: y, limit: height, minRun: minRun) { isVerticalLinePixel(x, $0) }
    }

    func isHorizontalLine(atX x: Int, y: Int, minRun: Int) -> Bool {
        guard isHorizontalLinePixel(x, y) else { return false }
        return run(from: x, limit: width, minRun: minRun) { isHorizontalLinePixel($0, y) }
    }

    /// 从 start 向两个方向数连续的线上点（允许 maxGap 的断点），够 minRun 就返回 true。
    private func run(from start: Int, limit: Int, minRun: Int, isLine: (Int) -> Bool) -> Bool {
        var length = 1
        for direction in [-1, 1] {
            var i = start + direction
            var gap = 0
            while i >= 0, i < limit {
                if isLine(i) { length += 1 + gap; gap = 0 } else {
                    gap += 1
                    if gap > maxGap { break }
                }
                if length >= minRun { return true }
                i += direction
            }
        }
        return length >= minRun
    }
}
