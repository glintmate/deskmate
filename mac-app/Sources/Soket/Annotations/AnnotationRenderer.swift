import AppKit
import SoketCore

extension RGBAColor {
    var cgColor: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
    var nsColor: NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: a) }
}

enum Drawing {
    /// 在 y 向下的上下文中正向绘制 CGImage。
    static func drawImageTopLeft(_ ctx: CGContext, _ image: CGImage, in rect: CGRect) {
        ctx.saveGState()
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(origin: .zero, size: rect.size))
        ctx.restoreGState()
    }

    static func textFont(size: CGFloat) -> NSFont {
        NSFont.systemFont(ofSize: size, weight: .semibold)
    }

    static func textAttributes(size: CGFloat, color: RGBAColor) -> [NSAttributedString.Key: Any] {
        [.font: textFont(size: size), .foregroundColor: color.nsColor]
    }
}

/// 把标注绘制到"y 向下、单位为显示器本地点"的 CGContext 中。
/// 要求当前 NSGraphicsContext 与该 CGContext 对应且 isFlipped = true（文字绘制依赖）。
@MainActor
final class AnnotationRenderer {
    private let capture: DisplayCapture
    private var pixelated: (image: CGImage, rect: CGRect)?

    init(capture: DisplayCapture) {
        self.capture = capture
    }

    func draw(_ items: [Annotation], in ctx: CGContext) {
        for a in items { draw(a, in: ctx) }
    }

    func draw(_ a: Annotation, in ctx: CGContext) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setStrokeColor(a.color.cgColor)
        ctx.setFillColor(a.color.cgColor)
        ctx.setLineWidth(a.width)
        ctx.setLineJoin(.round)
        ctx.setLineCap(.round)

        switch a.shape {
        case .rectangle(let r):
            ctx.stroke(r)
        case .ellipse(let r):
            ctx.strokeEllipse(in: r)
        case .arrow(let from, let to):
            let g = ArrowGeometry.geometry(from: from, to: to, lineWidth: a.width)
            guard !g.head.isEmpty else { return }
            ctx.move(to: from)
            ctx.addLine(to: g.shaftEnd)
            ctx.strokePath()
            ctx.move(to: g.head[0])
            ctx.addLine(to: g.head[1])
            ctx.addLine(to: g.head[2])
            ctx.closePath()
            ctx.fillPath()
        case .pen(let pts):
            if pts.count == 1 {
                let p = pts[0]
                ctx.fillEllipse(in: CGRect(x: p.x - a.width / 2, y: p.y - a.width / 2, width: a.width, height: a.width))
            } else {
                ctx.addPath(Self.smoothPath(pts))
                ctx.strokePath()
            }
        case .text(let s, let origin, let fontSize, let size):
            let attr = NSAttributedString(string: s, attributes: Drawing.textAttributes(size: fontSize, color: a.color))
            let rect = CGRect(origin: origin, size: CGSize(width: size.width + 2, height: size.height + 2))
            attr.draw(with: rect, options: [.usesLineFragmentOrigin])
        case .mosaic(let pts):
            drawMosaic(points: pts, brush: a.width, in: ctx)
        case .number(let n, let c, let d):
            let circle = CGRect(x: c.x - d / 2, y: c.y - d / 2, width: d, height: d)
            ctx.fillEllipse(in: circle)
            ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.9))
            ctx.setLineWidth(max(1.5, d / 16))
            ctx.strokeEllipse(in: circle.insetBy(dx: 0.75, dy: 0.75))
            let textColor: NSColor = a.color.isLight ? .black : .white
            let font = NSFont.monospacedDigitSystemFont(ofSize: d * (n >= 10 ? 0.46 : 0.56), weight: .bold)
            let str = NSAttributedString(string: "\(n)", attributes: [.font: font, .foregroundColor: textColor])
            let sz = str.size()
            str.draw(at: CGPoint(x: c.x - sz.width / 2, y: c.y - sz.height / 2))
        }
    }

    static func smoothPath(_ pts: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = pts.first else { return path }
        path.move(to: first)
        if pts.count < 3 {
            for p in pts.dropFirst() { path.addLine(to: p) }
            return path
        }
        for i in 1..<(pts.count - 1) {
            let mid = CGPoint(x: (pts[i].x + pts[i + 1].x) / 2, y: (pts[i].y + pts[i + 1].y) / 2)
            path.addQuadCurve(to: mid, control: pts[i])
        }
        path.addLine(to: pts[pts.count - 1])
        return path
    }

    // MARK: - 马赛克

    private func drawMosaic(points: [CGPoint], brush: CGFloat, in ctx: CGContext) {
        guard !points.isEmpty, let pix = pixelatedImage() else { return }
        let stroked: CGPath
        if points.count == 1 {
            let p = points[0]
            stroked = CGPath(ellipseIn: CGRect(x: p.x - brush / 2, y: p.y - brush / 2, width: brush, height: brush), transform: nil)
        } else {
            let path = CGMutablePath()
            path.addLines(between: points)
            stroked = path.copy(strokingWithWidth: brush, lineCap: .round, lineJoin: .round, miterLimit: 10)
        }
        ctx.addPath(stroked)
        ctx.clip()
        ctx.interpolationQuality = .none
        Drawing.drawImageTopLeft(ctx, pix.image, in: pix.rect)
    }

    /// 整个显示器的像素化版本（按块求平均），缓存。块与截图像素网格对齐，屏幕显示与导出结果一致。
    private func pixelatedImage() -> (image: CGImage, rect: CGRect)? {
        if let pixelated { return pixelated }
        let img = capture.image
        let scale = capture.space.pixelScale
        let block = max(4, Int((10 * scale).rounded()))
        let cols = (img.width + block - 1) / block
        let rows = (img.height + block - 1) / block
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let small = CGContext(data: nil, width: cols, height: rows, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        small.interpolationQuality = .high
        let w = CGFloat(img.width) / CGFloat(block)
        let h = CGFloat(img.height) / CGFloat(block)
        // CGContext 原点在左下；让图像顶边对齐上下文顶边
        small.draw(img, in: CGRect(x: 0, y: CGFloat(rows) - h, width: w, height: h))
        guard let out = small.makeImage() else { return nil }
        let rect = CGRect(x: 0, y: 0,
                          width: CGFloat(cols * block) / scale,
                          height: CGFloat(rows * block) / scale)
        pixelated = (out, rect)
        return pixelated
    }
}
