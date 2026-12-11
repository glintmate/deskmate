import Foundation

/// 剪贴板历史保留规则（三项同时生效）。
public struct ClipboardRetention: Codable, Equatable, Sendable {
    public enum MaxAge: Int, Codable, CaseIterable, Sendable {
        case days7 = 7, days30 = 30, days90 = 90, forever = 0

        public var title: String {
            switch self {
            case .days7: return L("7 天")
            case .days30: return L("30 天")
            case .days90: return L("90 天")
            case .forever: return L("永久")
            }
        }

        /// 早于该时间（按最后一次复制时间）的未固定记录会被清理；永久返回 nil。
        public func cutoff(from now: Date) -> Date? {
            rawValue == 0 ? nil : now.addingTimeInterval(-Double(rawValue) * 86_400)
        }
    }

    public static let maxItemsOptions = [200, 500, 1000]
    public static let maxImageBytesOptions: [Int64] = [200_000_000, 500_000_000, 1_000_000_000]

    public var maxAge: MaxAge
    public var maxItems: Int
    public var maxImageBytes: Int64

    public init(maxAge: MaxAge = .days30, maxItems: Int = 500, maxImageBytes: Int64 = 500_000_000) {
        self.maxAge = maxAge
        self.maxItems = maxItems
        self.maxImageBytes = maxImageBytes
    }

    public static let `default` = ClipboardRetention()
}

/// 手动清理。
public enum ClipboardCleanup: Equatable, Sendable {
    /// 清空全部；keepPinned 为 true 时保留已固定的
    case all(keepPinned: Bool)
    /// 清空图片（保留已固定的）
    case images
    /// 清空 N 天以前的记录（保留已固定的）
    case olderThan(days: Int)

    public func matches(_ item: ClipboardItem, now: Date) -> Bool {
        switch self {
        case .all(let keepPinned):
            return !(keepPinned && item.isPinned)
        case .images:
            return item.kind == .image && !item.isPinned
        case .olderThan(let days):
            return !item.isPinned && item.updatedAt < now.addingTimeInterval(-Double(days) * 86_400)
        }
    }
}

/// 存储占用统计。
public struct ClipboardUsage: Equatable, Sendable {
    public var itemCount: Int
    public var imageCount: Int
    /// 图片原图字节数（加密 blob 与缩略图的额外开销很小，不计入）
    public var imageBytes: Int64
    /// 占用的全部 blob 字节（图片 + 长文本全文）
    public var blobBytes: Int64

    public init(items: [ClipboardItem]) {
        itemCount = items.count
        imageCount = 0
        imageBytes = 0
        blobBytes = 0
        for item in items {
            if item.kind == .image {
                imageCount += 1
                imageBytes += Int64(item.byteCount)
                blobBytes += Int64(item.byteCount)
            } else if item.hasTextBlob {
                blobBytes += Int64(item.byteCount)
            }
        }
    }

    /// "共 N 条 · 图片 X MB"
    public var summary: String {
        L("共 %@ 条 · 图片 %@", "\(itemCount)", ByteSize.string(imageBytes))
    }
}

public enum ByteSize {
    /// 十进制单位：0 MB / 0.4 MB / 3.2 MB / 120 MB / 1.25 GB
    public static func string(_ bytes: Int64) -> String {
        if bytes <= 0 { return "0 MB" }
        let mb = Double(bytes) / 1_000_000
        if mb >= 1000 { return String(format: "%.2f GB", mb / 1000) }
        if mb >= 10 { return "\(Int(mb.rounded())) MB" }
        return String(format: "%.1f MB", max(0.1, mb))
    }

    /// 单个文件大小：KB 级别也显示
    public static func fileString(_ bytes: Int) -> String {
        if bytes < 1_000 { return "\(bytes) B" }
        if bytes < 1_000_000 { return "\(Int((Double(bytes) / 1_000).rounded())) KB" }
        return string(Int64(bytes))
    }
}
