import AppKit
import SoketCore

/// NSPasteboard.general 的 PasteboardAccess 实现。
final class SystemPasteboard: PasteboardAccess {
    let pasteboard: NSPasteboard

    init(_ pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    var changeCount: Int { pasteboard.changeCount }

    /// 所有剪贴板项上出现的类型（用于隐私标记检测）。
    var allTypes: [String] {
        var set = Set((pasteboard.types ?? []).map(\.rawValue))
        for item in pasteboard.pasteboardItems ?? [] {
            for t in item.types { set.insert(t.rawValue) }
        }
        return Array(set)
    }

    func snapshot() -> PasteboardSnapshot {
        PasteboardSnapshot(items: (pasteboard.pasteboardItems ?? []).map { item in
            PasteboardSnapshot.Item(representations: item.types.compactMap { t in
                item.data(forType: t).map { (type: t.rawValue, data: $0) }
            })
        })
    }

    @discardableResult
    func write(_ snapshot: PasteboardSnapshot) -> Int {
        pasteboard.clearContents()
        let items: [NSPasteboardItem] = snapshot.items.map { s in
            let item = NSPasteboardItem()
            for r in s.representations {
                item.setData(r.data, forType: NSPasteboard.PasteboardType(r.type))
            }
            return item
        }
        if !items.isEmpty {
            pasteboard.writeObjects(items)
        }
        return pasteboard.changeCount
    }
}

/// 从剪贴板读出的可记录内容。
enum CapturedClipboardContent {
    case text(String)
    case image(png: Data, width: Int, height: Int)
    case files([String])
}

enum PasteboardReader {
    /// 读取图片时允许的原始数据上限（TIFF 可能远大于转换后的 PNG）。
    static let maxRawImageBytes = 60_000_000

    enum ReadResult {
        case content(CapturedClipboardContent)
        case tooLarge
        case unsupported
    }

    /// 优先级：文件 → 文本 → 图片（Excel/Numbers 等复制表格时同时带文字和图片，用户期望的是文字）。
    static func read(_ pb: NSPasteboard) -> ReadResult {
        let types = Set((pb.types ?? []).map(\.rawValue))

        if types.contains(NSPasteboard.PasteboardType.fileURL.rawValue),
           let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            return .content(.files(urls.map(\.path)))
        }

        if let data = pb.data(forType: .string) {
            guard ClipboardPolicy.isTextWithinLimit(byteCount: data.count) else {
                return data.isEmpty ? .unsupported : .tooLarge
            }
            if let s = String(data: data, encoding: .utf8),
               !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .content(.text(s))
            }
        }

        let raw: (data: Data, isPNG: Bool)?
        if let png = pb.data(forType: .png) {
            raw = (png, true)
        } else if let tiff = pb.data(forType: .tiff) {
            raw = (tiff, false)
        } else {
            raw = nil
        }
        if let raw {
            guard raw.data.count <= maxRawImageBytes else { return .tooLarge }
            guard let rep = NSBitmapImageRep(data: raw.data) else { return .unsupported }
            let png = raw.isPNG ? raw.data : (rep.representation(using: .png, properties: [:]) ?? Data())
            guard ClipboardPolicy.isImageWithinLimit(byteCount: png.count) else { return png.isEmpty ? .unsupported : .tooLarge }
            return .content(.image(png: png, width: rep.pixelsWide, height: rep.pixelsHigh))
        }
        return .unsupported
    }

    /// 生成缩略图 PNG（最长边 maxPixels 像素）。
    static func thumbnailPNG(from png: Data, maxPixels: Int = 96) -> Data? {
        guard let src = CGImageSourceCreateWithData(png as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
    }

    /// 纯文本内容。
    static func textContent(_ text: String) -> PasteboardSnapshot {
        PasteboardSnapshot(items: [
            .init(representations: [(NSPasteboard.PasteboardType.string.rawValue, Data(text.utf8))]),
        ])
    }

    /// 某条记录写回剪贴板时的内容。
    static func pasteboardContent(for item: ClipboardItem, fullText: String?, png: Data?) -> PasteboardSnapshot? {
        switch item.kind {
        case .text:
            guard let text = fullText else { return nil }
            return textContent(text)
        case .image:
            guard let png else { return nil }
            var reps: [(type: String, data: Data)] = [(NSPasteboard.PasteboardType.png.rawValue, png)]
            if let tiff = NSBitmapImageRep(data: png)?.tiffRepresentation {
                reps.append((NSPasteboard.PasteboardType.tiff.rawValue, tiff))
            }
            return PasteboardSnapshot(items: [.init(representations: reps)])
        case .files:
            let paths = item.filePaths ?? []
            guard !paths.isEmpty else { return nil }
            return PasteboardSnapshot(items: paths.map { path in
                .init(representations: [
                    (NSPasteboard.PasteboardType.fileURL.rawValue, Data(URL(fileURLWithPath: path).absoluteString.utf8)),
                    (NSPasteboard.PasteboardType.string.rawValue, Data(path.utf8)),
                ])
            })
        }
    }
}
