import CryptoKit
import Foundation

public enum ClipboardContentKind: String, Codable, Sendable {
    case text, image, files
}

/// 一条剪贴板记录。大内容（长文本 / 图片）的完整数据存在独立的加密 blob 里，索引只保留预览用的部分。
public struct ClipboardItem: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var kind: ClipboardContentKind
    /// 文本：短文本为全文；长文本为开头一部分（全文在 blob 中，`hasTextBlob == true`）。
    public var text: String?
    public var hasTextBlob: Bool
    /// 图片：PNG 存在 blob，缩略图存在 thumb blob。
    public var imageWidth: Int?
    public var imageHeight: Int?
    public var byteCount: Int
    /// 文件：只保存路径，从不复制文件本身。
    public var filePaths: [String]?
    /// 内容的 SHA-256（十六进制），用于去重。
    public var contentHash: String
    public var sourceBundleID: String?
    public var sourceAppName: String?
    public var createdAt: Date
    public var updatedAt: Date
    public var isPinned: Bool
    /// 图片中识别出的文字（仅用于辨认和搜索，图片本身保留）。旧版本索引中没有此字段，解码为 nil。
    public var ocrText: String?
    /// 文字识别状态；nil 表示尚未识别。
    public var ocrStatus: ClipboardOCRStatus?

    public init(id: UUID = UUID(), kind: ClipboardContentKind, text: String? = nil, hasTextBlob: Bool = false,
                imageWidth: Int? = nil, imageHeight: Int? = nil, byteCount: Int = 0, filePaths: [String]? = nil,
                contentHash: String, sourceBundleID: String? = nil, sourceAppName: String? = nil,
                createdAt: Date = Date(), updatedAt: Date? = nil, isPinned: Bool = false) {
        self.id = id; self.kind = kind; self.text = text; self.hasTextBlob = hasTextBlob
        self.imageWidth = imageWidth; self.imageHeight = imageHeight; self.byteCount = byteCount
        self.filePaths = filePaths; self.contentHash = contentHash
        self.sourceBundleID = sourceBundleID; self.sourceAppName = sourceAppName
        self.createdAt = createdAt; self.updatedAt = updatedAt ?? createdAt; self.isPinned = isPinned
    }

    /// 索引里内联保存全文的上限；超过则全文进 blob，索引只存开头。
    public static let inlineTextLimitBytes = 32 * 1024
    public static let inlineTextPrefixCharacters = 8_000

    /// 构造文本记录。返回记录与需要写入 blob 的全文数据（短文本为 nil）。
    public static func text(_ s: String, source: (bundleID: String?, name: String?) = (nil, nil),
                            now: Date = Date()) -> (item: ClipboardItem, blob: Data?) {
        let data = Data(s.utf8)
        let hash = contentHash(kind: .text, payload: data)
        let large = data.count > inlineTextLimitBytes
        let item = ClipboardItem(kind: .text, text: large ? String(s.prefix(inlineTextPrefixCharacters)) : s,
                                 hasTextBlob: large, byteCount: data.count, contentHash: hash,
                                 sourceBundleID: source.bundleID, sourceAppName: source.name, createdAt: now)
        return (item, large ? data : nil)
    }

    public static func image(png: Data, width: Int, height: Int, source: (bundleID: String?, name: String?) = (nil, nil),
                             now: Date = Date()) -> ClipboardItem {
        ClipboardItem(kind: .image, imageWidth: width, imageHeight: height, byteCount: png.count,
                      contentHash: contentHash(kind: .image, payload: png),
                      sourceBundleID: source.bundleID, sourceAppName: source.name, createdAt: now)
    }

    public static func files(_ paths: [String], source: (bundleID: String?, name: String?) = (nil, nil),
                             now: Date = Date()) -> ClipboardItem {
        let joined = paths.joined(separator: "\n")
        return ClipboardItem(kind: .files, text: joined, byteCount: joined.utf8.count, filePaths: paths,
                             contentHash: contentHash(kind: .files, payload: Data(joined.utf8)),
                             sourceBundleID: source.bundleID, sourceAppName: source.name, createdAt: now)
    }

    public static func contentHash(kind: ClipboardContentKind, payload: Data) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(kind.rawValue.utf8))
        hasher.update(data: Data([0]))
        hasher.update(data: payload)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 列表中显示的一两行预览。
    public var previewText: String {
        switch kind {
        case .text:
            return ClipboardPreview.collapse(text ?? "", maxCharacters: 160)
        case .image:
            if let w = imageWidth, let h = imageHeight { return L("图片") + " \(w) × \(h)" }
            return L("图片")
        case .files:
            let names = (filePaths ?? []).map { ($0 as NSString).lastPathComponent }
            if names.count <= 1 { return names.first ?? L("文件") }
            return names.prefix(3).joined(separator: L("、")) + (names.count > 3 ? L(" 等 %@ 个文件", "\(names.count)") : "")
        }
    }

    /// 搜索时匹配的文本（限制长度，避免对超长文本逐字符扫描）。
    public var searchableText: String {
        var parts: [String] = []
        switch kind {
        case .text: parts.append(String((text ?? "").prefix(ClipboardSearch.maxScanCharacters)))
        case .image:
            parts.append(L("图片 image png"))
            if let ocr = ocrText { parts.append(String(ocr.prefix(ClipboardSearch.maxScanCharacters))) }
        case .files: parts.append((filePaths ?? []).joined(separator: " "))
        }
        if let name = sourceAppName { parts.append(name) }
        return parts.joined(separator: " ")
    }
}

public enum ClipboardOCRStatus: String, Codable, Sendable {
    /// 识别完成且有文字
    case done
    /// 识别完成但没有文字
    case noText
    /// 识别失败（数据丢失等）
    case failed
}

extension ClipboardItem {
    /// 图片且尚未识别文字。
    public var needsOCR: Bool { kind == .image && ocrStatus == nil }

    /// 识别文字的第一行（折叠空白），没有时为 nil。
    public var ocrFirstLine: String? {
        guard let ocr = ocrText else { return nil }
        let line = ocr.split(whereSeparator: \.isNewline).lazy
            .map { ClipboardPreview.collapse(String($0), maxCharacters: 80) }
            .first { !$0.isEmpty }
        return line
    }
}

public enum ClipboardOCRText {
    public static let maxCharacters = 5_000

    /// 去掉首尾空白与空行，截断到 maxCharacters。
    public static func normalize(_ text: String, maxCharacters: Int = maxCharacters) -> String {
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let joined = lines.joined(separator: "\n")
        return joined.count > maxCharacters ? String(joined.prefix(maxCharacters)) : joined
    }

    /// 识别前是否需要缩小图片：最长边超过 maxSide 时返回缩小后的最长边像素，否则 nil。
    public static func downscaledMaxSide(width: Int, height: Int, maxSide: Int = 4096) -> Int? {
        max(width, height) > maxSide ? maxSide : nil
    }
}

public enum ClipboardPreview {
    /// 把所有空白（含换行、制表符）折叠为单个空格并去掉首尾空白，超长时截断并加"…"。
    public static func collapse(_ s: String, maxCharacters: Int) -> String {
        // 先取一段足够长的前缀，避免对 1MB 文本整体处理
        let head = s.prefix(maxCharacters * 4 + 64)
        var out = ""
        out.reserveCapacity(min(head.count, maxCharacters + 1))
        var pendingSpace = false
        var count = 0
        for ch in head {
            if ch.isWhitespace || ch.isNewline {
                pendingSpace = !out.isEmpty
                continue
            }
            if pendingSpace {
                out.append(" "); count += 1
                pendingSpace = false
            }
            if count >= maxCharacters { return out + "…" }
            out.append(ch); count += 1
        }
        if head.endIndex != s.endIndex, !out.isEmpty { return out + "…" }
        return out
    }
}
