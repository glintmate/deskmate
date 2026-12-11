import AppKit
import ImageIO
import SoketCore
import UniformTypeIdentifiers

@MainActor
enum ImageExporter {
    /// 以截图原生像素分辨率渲染"选区 + 标注"。
    static func render(capture: DisplayCapture, selection: CGRect, annotations: [Annotation],
                       renderer: AnnotationRenderer) -> CGImage? {
        let space = capture.space
        let pixelRect = space.pixelRect(fromLocal: selection)
            .intersection(CGRect(x: 0, y: 0, width: capture.image.width, height: capture.image.height))
        guard !pixelRect.isNull, pixelRect.width >= 1, pixelRect.height >= 1,
              let cropped = capture.image.cropping(to: pixelRect) else { return nil }

        let width = Int(pixelRect.width)
        let height = Int(pixelRect.height)
        var colorSpace = capture.image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        if colorSpace.model != .rgb || !colorSpace.supportsOutput {
            colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        }
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }

        // 变换为 y 向下的显示器本地点坐标
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        ctx.scaleBy(x: space.pixelScale, y: space.pixelScale)
        let localCrop = space.localRect(fromPixel: pixelRect)
        ctx.translateBy(x: -localCrop.minX, y: -localCrop.minY)

        ctx.interpolationQuality = .none
        Drawing.drawImageTopLeft(ctx, cropped, in: localCrop)

        if !annotations.isEmpty {
            ctx.interpolationQuality = .high
            ctx.setShouldAntialias(true)
            ctx.clip(to: localCrop)
            let nsctx = NSGraphicsContext(cgContext: ctx, flipped: true)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsctx
            renderer.draw(annotations, in: ctx)
            NSGraphicsContext.restoreGraphicsState()
        }
        return ctx.makeImage()
    }

    /// PNG 编码，写入 DPI 使 Retina 截图在预览中按点尺寸显示。
    static func pngData(_ image: CGImage, pixelScale: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        let dpi = 72 * pixelScale
        let props: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi,
        ]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    static func copyToPasteboard(png: Data, image: CGImage) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.declareTypes([.png, .tiff], owner: nil)
        pb.setData(png, forType: .png)
        if let tiff = NSBitmapImageRep(cgImage: image).tiffRepresentation {
            pb.setData(tiff, forType: .tiff)
        }
    }

    /// 弹出保存面板；返回 true 表示已保存。
    static func runSavePanel(png: Data) -> Bool {
        let panel = NSSavePanel()
        panel.title = L("保存截图")
        panel.prompt = L("保存")
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        panel.nameFieldStringValue = ScreenshotFileName.make()
        panel.level = .modalPanel
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        do {
            try png.write(to: url, options: .atomic)
            return true
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = L("保存失败")
            alert.runModal()
            return false
        }
    }
}
