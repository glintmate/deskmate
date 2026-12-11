import AppKit
import SoketCore

/// 光标旁的放大镜：放大像素、十字准线、像素坐标、尺寸与颜色。
@MainActor
final class LoupeRenderer {
    private let capture: DisplayCapture
    static let columns = 17
    static let rows = 13
    static let cell: CGFloat = 8
    static let infoHeight: CGFloat = 50

    init(capture: DisplayCapture) {
        self.capture = capture
    }

    static var size: CGSize {
        CGSize(width: CGFloat(columns) * cell, height: CGFloat(rows) * cell + infoHeight)
    }

    func draw(in ctx: CGContext, cursor: CGPoint, bounds: CGRect, selectionSize: (width: Int, height: Int)?) {
        let frame = SelectionGeometry.loupeFrame(size: Self.size, cursor: cursor, bounds: bounds)
        let zoomRect = CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: CGFloat(Self.rows) * Self.cell)
        let (px, py) = capture.space.pixelPoint(fromLocal: cursor)
        let img = capture.image

        ctx.saveGState()
        // 背景
        ctx.setFillColor(CGColor(gray: 0.1, alpha: 0.92))
        ctx.fill(frame)

        // 放大的像素
        let half = (Self.columns / 2, Self.rows / 2)
        let wanted = CGRect(x: px - half.0, y: py - half.1, width: Self.columns, height: Self.rows)
        let available = wanted.intersection(CGRect(x: 0, y: 0, width: img.width, height: img.height))
        if !available.isNull, available.width > 0, available.height > 0, let crop = img.cropping(to: available) {
            let dest = CGRect(
                x: zoomRect.minX + (available.minX - wanted.minX) * Self.cell,
                y: zoomRect.minY + (available.minY - wanted.minY) * Self.cell,
                width: available.width * Self.cell,
                height: available.height * Self.cell
            )
            ctx.saveGState()
            ctx.clip(to: zoomRect)
            ctx.interpolationQuality = .none
            Drawing.drawImageTopLeft(ctx, crop, in: dest)
            ctx.restoreGState()
        }

        // 十字准线
        let cx = zoomRect.minX + CGFloat(half.0) * Self.cell
        let cy = zoomRect.minY + CGFloat(half.1) * Self.cell
        ctx.setFillColor(CGColor(srgbRed: 0.16, green: 0.56, blue: 1, alpha: 0.35))
        // 横竖两条半透明带，中心格保持原色
        ctx.fill(CGRect(x: zoomRect.minX, y: cy, width: cx - zoomRect.minX, height: Self.cell))
        ctx.fill(CGRect(x: cx + Self.cell, y: cy, width: zoomRect.maxX - cx - Self.cell, height: Self.cell))
        ctx.fill(CGRect(x: cx, y: zoomRect.minY, width: Self.cell, height: cy - zoomRect.minY))
        ctx.fill(CGRect(x: cx, y: cy + Self.cell, width: Self.cell, height: zoomRect.maxY - cy - Self.cell))
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.95))
        ctx.setLineWidth(1)
        ctx.stroke(CGRect(x: cx, y: cy, width: Self.cell, height: Self.cell).insetBy(dx: 0.5, dy: 0.5))

        // 边框
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.5))
        ctx.stroke(frame.insetBy(dx: 0.5, dy: 0.5))
        ctx.restoreGState()

        // 文字信息
        var lines = [L("坐标") + " (\(px), \(py))"]
        if let s = selectionSize { lines.append(L("尺寸") + " \(s.width) × \(s.height)") }
        if let hex = pixelHex(x: px, y: py) { lines.append(L("颜色") + " \(hex)") }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
            .foregroundColor: NSColor.white,
        ]
        var y = zoomRect.maxY + 3
        for line in lines {
            (line as NSString).draw(at: CGPoint(x: frame.minX + 6, y: y), withAttributes: attrs)
            y += 15
        }
    }

    /// 读取单个像素颜色（绘制到 1×1 sRGB 上下文，避免处理各种像素格式）。
    private func pixelHex(x: Int, y: Int) -> String? {
        let img = capture.image
        guard x >= 0, y >= 0, x < img.width, y < img.height,
              let one = img.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var bytes = [UInt8](repeating: 0, count: 4)
        let ok = bytes.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            ctx.draw(one, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard ok else { return nil }
        return String(format: "#%02X%02X%02X", bytes[0], bytes[1], bytes[2])
    }
}
