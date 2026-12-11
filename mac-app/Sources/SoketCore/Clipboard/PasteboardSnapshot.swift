import Foundation

/// 剪贴板完整快照：每个剪贴板项的每种类型及其原始数据。用于"粘贴历史记录后恢复原剪贴板"。
public struct PasteboardSnapshot: Equatable, Sendable {
    public struct Item: Equatable, Sendable {
        /// 保持原始类型顺序（顺序代表"首选表示"）。
        public var representations: [(type: String, data: Data)]

        public init(representations: [(type: String, data: Data)]) {
            self.representations = representations
        }

        public var types: [String] { representations.map(\.type) }

        public func data(forType type: String) -> Data? {
            representations.first { $0.type == type }?.data
        }

        public static func == (lhs: Item, rhs: Item) -> Bool {
            lhs.representations.count == rhs.representations.count
                && zip(lhs.representations, rhs.representations).allSatisfy { $0.type == $1.type && $0.data == $1.data }
        }
    }

    public var items: [Item]

    public init(items: [Item]) { self.items = items }

    public static let empty = PasteboardSnapshot(items: [])

    public var isEmpty: Bool { items.isEmpty }
    public var allTypes: [String] { items.flatMap(\.types) }
    public var totalBytes: Int { items.reduce(0) { $0 + $1.representations.reduce(0) { $0 + $1.data.count } } }
}

/// 剪贴板读写的抽象（App 里由 NSPasteboard 实现，测试里用假实现）。
public protocol PasteboardAccess: AnyObject {
    var changeCount: Int { get }
    func snapshot() -> PasteboardSnapshot
    /// 清空并写入快照内容，返回写入后的 changeCount。
    @discardableResult func write(_ snapshot: PasteboardSnapshot) -> Int
}

/// 追踪剪贴板变化，区分"用户复制"与"本 App 自己的写入"（临时写入 / 恢复），后者不进入历史。
public struct ClipboardChangeTracker: Sendable {
    public private(set) var lastSeenChangeCount: Int

    public init(initialChangeCount: Int) {
        lastSeenChangeCount = initialChangeCount
    }

    /// 本 App 刚写完剪贴板后调用（传入写入后的 changeCount）。
    public mutating func noteSelfWrite(changeCount: Int) {
        lastSeenChangeCount = changeCount
    }

    /// 轮询：返回 true 表示发生了需要记录的外部变化。
    public mutating func poll(currentChangeCount: Int) -> Bool {
        guard currentChangeCount != lastSeenChangeCount else { return false }
        lastSeenChangeCount = currentChangeCount
        return true
    }
}

/// "临时写入 → 模拟 ⌘V → 恢复"流程中与平台无关的部分。
public final class TemporaryPasteSession {
    private let pasteboard: PasteboardAccess
    public let original: PasteboardSnapshot
    public private(set) var temporaryChangeCount: Int?

    public init(pasteboard: PasteboardAccess) {
        self.pasteboard = pasteboard
        self.original = pasteboard.snapshot()
    }

    /// 写入要粘贴的内容，返回写入后的 changeCount（调用方应告知 tracker）。
    @discardableResult
    public func writeTemporary(_ content: PasteboardSnapshot) -> Int {
        let cc = pasteboard.write(content)
        temporaryChangeCount = cc
        return cc
    }

    /// 恢复原内容。若期间剪贴板被其他程序改动（changeCount 不是临时写入时的值），不恢复，避免覆盖用户新复制的内容。
    /// 返回恢复后的 changeCount；未恢复时返回 nil。
    public func restoreIfUnchanged() -> Int? {
        guard let temp = temporaryChangeCount, pasteboard.changeCount == temp else { return nil }
        return pasteboard.write(original)
    }
}
