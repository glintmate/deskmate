import Foundation

/// 剪贴板历史（最新在前）：去重、清理、固定、删除、文字识别结果。纯值类型，便于测试。
public struct ClipboardHistory: Equatable, Sendable {
    public private(set) var items: [ClipboardItem]

    public init(items: [ClipboardItem] = []) {
        self.items = items
    }

    public enum RecordOutcome: Equatable, Sendable {
        /// 新增（之后应调用 `enforce` 按保留规则清理）。
        case inserted
        /// 内容已存在：移到最前并更新时间，不新建。
        case movedToTop(id: UUID)
    }

    /// 记录一次新复制。相同内容（contentHash 相同）只移动到最前。
    @discardableResult
    public mutating func record(_ candidate: ClipboardItem, now: Date = Date()) -> RecordOutcome {
        if let idx = items.firstIndex(where: { $0.contentHash == candidate.contentHash }) {
            var existing = items.remove(at: idx)
            existing.updatedAt = now
            if existing.sourceBundleID == nil {
                existing.sourceBundleID = candidate.sourceBundleID
                existing.sourceAppName = candidate.sourceAppName
            }
            items.insert(existing, at: 0)
            return .movedToTop(id: existing.id)
        }
        var fresh = candidate
        fresh.updatedAt = now
        items.insert(fresh, at: 0)
        return .inserted
    }

    /// 按保留规则清理，返回被移除的记录（调用方需删除其加密 blob）。
    /// 顺序：先按时间，再按条数，最后按图片总空间；每一步都从最旧的**未固定**记录开始，固定的记录永远不会被自动清理。
    @discardableResult
    public mutating func enforce(_ retention: ClipboardRetention, now: Date = Date()) -> [ClipboardItem] {
        var removed: [ClipboardItem] = []

        if let cutoff = retention.maxAge.cutoff(from: now) {
            let (keep, drop) = items.partitioned { $0.isPinned || $0.updatedAt >= cutoff }
            items = keep
            removed += drop
        }

        while items.count > retention.maxItems {
            guard let idx = items.lastIndex(where: { !$0.isPinned }) else { break }
            removed.append(items.remove(at: idx))
        }

        var imageBytes = ClipboardUsage(items: items).imageBytes
        while imageBytes > retention.maxImageBytes {
            guard let idx = items.lastIndex(where: { !$0.isPinned && $0.kind == .image }) else { break }
            let item = items.remove(at: idx)
            imageBytes -= Int64(item.byteCount)
            removed.append(item)
        }
        return removed
    }

    /// 手动清理会删除哪些记录（不修改历史，用于确认对话框）。
    public func candidates(for cleanup: ClipboardCleanup, now: Date = Date()) -> [ClipboardItem] {
        items.filter { cleanup.matches($0, now: now) }
    }

    /// 执行手动清理，返回被移除的记录。
    @discardableResult
    public mutating func apply(_ cleanup: ClipboardCleanup, now: Date = Date()) -> [ClipboardItem] {
        let (drop, keep) = items.partitioned { cleanup.matches($0, now: now) }
        items = keep
        return drop
    }

    public func item(id: UUID) -> ClipboardItem? {
        items.first { $0.id == id }
    }

    /// "仅复制"：移到最前并更新时间。
    public mutating func moveToTop(id: UUID, now: Date = Date()) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        var item = items.remove(at: idx)
        item.updatedAt = now
        items.insert(item, at: 0)
    }

    public mutating func togglePin(id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].isPinned.toggle()
    }

    @discardableResult
    public mutating func remove(id: UUID) -> ClipboardItem? {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return nil }
        return items.remove(at: idx)
    }

    /// 清空全部（包括已固定的），返回被移除的记录。
    @discardableResult
    public mutating func removeAll() -> [ClipboardItem] {
        let old = items
        items = []
        return old
    }

    /// 写入文字识别结果。记录已被删除时返回 false（结果应丢弃）。
    @discardableResult
    public mutating func applyOCR(id: UUID, text: String?) -> Bool {
        guard let idx = items.firstIndex(where: { $0.id == id }), items[idx].kind == .image else { return false }
        let normalized = text.map { ClipboardOCRText.normalize($0) } ?? ""
        items[idx].ocrText = normalized.isEmpty ? nil : normalized
        items[idx].ocrStatus = normalized.isEmpty ? .noText : .done
        return true
    }

    /// 标记识别失败（例如图片数据丢失），避免反复重试。
    public mutating func markOCRFailed(id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].ocrStatus = .failed
    }
}

extension Array {
    /// 按条件拆成（满足, 不满足）两组，保持原顺序。
    func partitioned(by predicate: (Element) -> Bool) -> ([Element], [Element]) {
        var yes: [Element] = [], no: [Element] = []
        for e in self { if predicate(e) { yes.append(e) } else { no.append(e) } }
        return (yes, no)
    }
}

/// 选择器顶部的类型筛选。
public enum ClipboardFilter: Int, CaseIterable, Sendable {
    case all, text, image, files

    public var title: String {
        switch self {
        case .all: return L("全部")
        case .text: return L("文字")
        case .image: return L("图片")
        case .files: return L("文件")
        }
    }

    public func includes(_ item: ClipboardItem) -> Bool {
        switch self {
        case .all: return true
        case .text: return item.kind == .text
        case .image: return item.kind == .image
        case .files: return item.kind == .files
        }
    }

    /// 循环切换到下一个/上一个筛选。
    public func shifted(by delta: Int) -> ClipboardFilter {
        let all = Self.allCases
        let n = all.count
        return all[((rawValue + delta) % n + n) % n]
    }
}

public enum ClipboardSearch {
    public static let maxScanCharacters = 20_000

    /// 模糊匹配：忽略大小写与变音符；查询按空白拆分成多个词，每个词都要匹配。
    /// 单个词先按子串匹配，不行再按"按顺序出现"的子序列匹配（例如 "cfg" 能匹配 "config"）。
    public static func matches(_ item: ClipboardItem, query: String) -> Bool {
        let tokens = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if tokens.isEmpty { return true }
        let haystack = normalize(item.searchableText)
        return tokens.allSatisfy { token in
            let t = normalize(token)
            return haystack.contains(t) || isSubsequence(t, of: haystack)
        }
    }

    static func normalize(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    static func isSubsequence(_ needle: String, of haystack: String) -> Bool {
        // 太短的词做子序列匹配几乎总会命中，没有意义
        guard needle.count >= 2 else { return false }
        var it = needle.makeIterator()
        var current = it.next()
        for ch in haystack {
            guard let c = current else { break }
            if ch == c { current = it.next() }
        }
        return current == nil
    }
}

/// 选择器列表：已固定在上、最近在下；前 9 条可见记录对应 ⌘1…⌘9。
public struct ClipboardListModel: Equatable, Sendable {
    public enum Row: Equatable, Sendable {
        case header(String)
        case item(ClipboardItem, shortcut: Int?)
    }

    public let rows: [Row]
    public let query: String
    public let filter: ClipboardFilter

    public init(items: [ClipboardItem], query: String, filter: ClipboardFilter = .all) {
        self.query = query
        self.filter = filter
        let visible = items.filter { filter.includes($0) && ClipboardSearch.matches($0, query: query) }
        let pinned = visible.filter(\.isPinned)
        let recent = visible.filter { !$0.isPinned }
        var rows: [Row] = []
        var n = 0
        func add(_ item: ClipboardItem) {
            n += 1
            rows.append(.item(item, shortcut: n <= 9 ? n : nil))
        }
        if !pinned.isEmpty {
            rows.append(.header(L("已固定")))
            pinned.forEach(add)
            if !recent.isEmpty { rows.append(.header(L("最近"))) }
        }
        recent.forEach(add)
        self.rows = rows
    }

    public var itemCount: Int {
        rows.reduce(0) { if case .item = $1 { return $0 + 1 } else { return $0 } }
    }

    public func item(at row: Int) -> ClipboardItem? {
        guard rows.indices.contains(row), case .item(let item, _) = rows[row] else { return nil }
        return item
    }

    public func isSelectable(_ row: Int) -> Bool { item(at: row) != nil }

    /// ⌘N 对应的记录（N 从 1 开始）。
    public func item(forShortcut n: Int) -> ClipboardItem? {
        for row in rows {
            if case .item(let item, let s) = row, s == n { return item }
        }
        return nil
    }

    public func row(of id: UUID) -> Int? {
        rows.firstIndex { if case .item(let item, _) = $0 { return item.id == id } else { return false } }
    }

    public var firstSelectableRow: Int? { rows.indices.first(where: isSelectable) }

    /// 从 `current` 向上/下移动到下一个可选行（跳过分组标题），到头则停住。
    public func move(from current: Int?, by delta: Int) -> Int? {
        guard let current, isSelectable(current) else { return firstSelectableRow }
        var i = current
        while true {
            i += delta > 0 ? 1 : -1
            guard rows.indices.contains(i) else { return current }
            if isSelectable(i) { return i }
        }
    }

    /// 为空时显示的提示；有内容时返回 nil。
    public func emptyMessage(isPaused: Bool) -> String? {
        guard itemCount == 0 else { return nil }
        if !query.trimmingCharacters(in: .whitespaces).isEmpty || filter != .all { return L("没有匹配的内容") }
        if isPaused { return L("记录已暂停") }
        return L("还没有剪贴板记录")
    }
}
