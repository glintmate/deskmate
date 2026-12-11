import AppKit
import SoketCore

/// 剪贴板历史：轮询记录、加密持久化、保留规则清理、图片文字识别、写回剪贴板。
@MainActor
final class ClipboardManager {
    static let didChange = Notification.Name("SoketClipboardHistoryDidChange")
    private static let pausedKey = "clipboard.paused"
    /// 缩略图最长边像素（列表中约 64pt 高，Retina 下足够清晰）。
    static let thumbnailMaxPixels = 256

    private(set) var history = ClipboardHistory()
    let pasteboard = SystemPasteboard()
    private var tracker: ClipboardChangeTracker
    private var store: ClipboardStore?
    private var pollTimer: Timer?
    private var retentionTimer: Timer?
    private var saveWork: DispatchWorkItem?
    private let thumbnails = NSCache<NSUUID, NSImage>()
    private var appIcons: [String: NSImage] = [:]
    private let ocr = ClipboardOCRService()
    private var ocrQueued: Set<UUID> = []
    private var lastOCREnabled: Bool
    private var settingsObserver: NSObjectProtocol?
    /// 存储不可用时的内存 blob。
    private var memoryBlobs: [UUID: Data] = [:]
    /// 前台 App 忽略名单（默认值来自 ClipboardPolicy，便于以后做成可配置）。
    var ignoredBundleIDs = ClipboardPolicy.defaultIgnoredBundleIDs
    /// 存储不可用时的说明（例如钥匙串拒绝访问），此时只在内存中记录。
    private(set) var storageProblem: String?

    init() {
        tracker = ClipboardChangeTracker(initialChangeCount: NSPasteboard.general.changeCount)
        lastOCREnabled = SettingsStore.shared.clipboardOCREnabled
    }

    var isPaused: Bool {
        get { UserDefaults.standard.bool(forKey: Self.pausedKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.pausedKey)
            notify()
        }
    }

    var retention: ClipboardRetention { SettingsStore.shared.clipboardRetention }
    var ocrEnabled: Bool { SettingsStore.shared.clipboardOCREnabled }
    var usage: ClipboardUsage { ClipboardUsage(items: history.items) }

    // MARK: - 启动

    func start() {
        do {
            let (key, source) = try ClipboardKeychain.loadOrCreateKey()
            NSLog("%@", "我的工具[剪贴板] 加密密钥来源：\(source.rawValue)")
            let store = ClipboardStore(key: key)
            try store.ensureDirectories()
            self.store = store
            history = ClipboardHistory(items: store.loadIndex())
        } catch {
            storageProblem = "\(error)"
            NSLog("%@", "我的工具[剪贴板] 加密存储不可用，本次只在内存中记录：\(error)")
        }
        // 启动时剪贴板里已有的内容不算"新复制"
        tracker = ClipboardChangeTracker(initialChangeCount: pasteboard.changeCount)

        let poll = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollNow() }
        }
        poll.tolerance = 0.1
        RunLoop.main.add(poll, forMode: .common)
        pollTimer = poll

        // 空闲时也要让"保留时间"生效
        let hourly = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.enforceRetention() }
        }
        hourly.tolerance = 300
        RunLoop.main.add(hourly, forMode: .common)
        retentionTimer = hourly

        settingsObserver = NotificationCenter.default.addObserver(
            forName: SettingsStore.clipboardSettingsDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.settingsChanged() }
        }

        enforceRetention()
        scheduleOCRForPendingItems()
    }

    func flush() {
        saveWork?.cancel()
        saveNow()
    }

    private func settingsChanged() {
        enforceRetention()
        let enabled = ocrEnabled
        if enabled != lastOCREnabled {
            lastOCREnabled = enabled
            if enabled {
                scheduleOCRForPendingItems()
            } else {
                ocr.cancelPending()
                ocrQueued.removeAll()
            }
            notify()
        }
    }

    // MARK: - 记录

    /// 为 true 时暂不记录（翻译取词模拟 ⌘C 期间），结束后由调用方 noteSelfWrite 跳过这段变化。
    var isCaptureSuspended = false

    func pollNow() {
        guard !isCaptureSuspended else { return }
        guard tracker.poll(currentChangeCount: pasteboard.changeCount) else { return }
        captureCurrentPasteboard()
    }

    /// 本 App 写入剪贴板后调用，避免把自己的写入记进历史。
    func noteSelfWrite(changeCount: Int) {
        tracker.noteSelfWrite(changeCount: changeCount)
    }

    private func captureCurrentPasteboard() {
        let front = NSWorkspace.shared.frontmostApplication
        if ClipboardPolicy.skipReason(types: pasteboard.allTypes, frontmostBundleID: front?.bundleIdentifier,
                                      isPaused: isPaused, ignoredBundleIDs: ignoredBundleIDs) != nil {
            return
        }
        guard case .content(let content) = PasteboardReader.read(pasteboard.pasteboard) else { return }
        let source = (bundleID: front?.bundleIdentifier, name: front?.localizedName)
        let now = Date()

        switch content {
        case .text(let s):
            let built = ClipboardItem.text(s, source: source, now: now)
            record(built.item, payload: built.blob, thumbnail: nil)
        case .image(let png, let w, let h):
            let item = ClipboardItem.image(png: png, width: w, height: h, source: source, now: now)
            record(item, payload: png, thumbnail: { PasteboardReader.thumbnailPNG(from: png, maxPixels: Self.thumbnailMaxPixels) })
        case .files(let paths):
            record(ClipboardItem.files(paths, source: source, now: now), payload: nil, thumbnail: nil)
        }
    }

    private func record(_ item: ClipboardItem, payload: Data?, thumbnail: (() -> Data?)?) {
        switch history.record(item) {
        case .movedToTop:
            break
        case .inserted:
            if let store {
                do {
                    if let payload { try store.saveBlob(payload, id: item.id, kind: .payload) }
                    if let thumb = thumbnail?() { try store.saveBlob(thumb, id: item.id, kind: .thumbnail) }
                } catch {
                    NSLog("%@", "我的工具[剪贴板] 保存内容失败：\(error)")
                }
            } else if let payload {
                memoryBlobs[item.id] = payload
            }
            removeItemsAndBlobs(history.enforce(retention))
            if let saved = history.item(id: item.id) { scheduleOCR(for: saved) }
        }
        scheduleSave()
        notify()
    }

    private func removeBlobs(_ item: ClipboardItem) {
        store?.deleteBlobs(id: item.id)
        memoryBlobs[item.id] = nil
        thumbnails.removeObject(forKey: item.id as NSUUID)
        ocrQueued.remove(item.id)
    }

    private func removeItemsAndBlobs(_ removed: [ClipboardItem]) {
        removed.forEach(removeBlobs)
    }

    // MARK: - 保留与清理

    /// 按设置清理（启动、每次新增、设置变化、每小时）。
    func enforceRetention() {
        let removed = history.enforce(retention)
        guard !removed.isEmpty else { return }
        removeItemsAndBlobs(removed)
        scheduleSave()
        notify()
    }

    func cleanupCandidates(_ cleanup: ClipboardCleanup) -> [ClipboardItem] {
        history.candidates(for: cleanup)
    }

    func performCleanup(_ cleanup: ClipboardCleanup) {
        if cleanup == .all(keepPinned: false) {
            clearAll()
            return
        }
        let removed = history.apply(cleanup)
        guard !removed.isEmpty else { return }
        removeItemsAndBlobs(removed)
        scheduleSave()
        notify()
    }

    func clearAll() {
        history.removeAll()
        memoryBlobs.removeAll()
        thumbnails.removeAllObjects()
        ocrQueued.removeAll()
        saveWork?.cancel()
        store?.wipe()
        notify()
    }

    // MARK: - 文字识别

    func isOCRPending(_ item: ClipboardItem) -> Bool {
        ocrEnabled && item.needsOCR
    }

    private func scheduleOCRForPendingItems() {
        guard ocrEnabled else { return }
        // 从新到旧识别，最近复制的图片最先可搜索
        for item in history.items where item.needsOCR {
            scheduleOCR(for: item)
        }
    }

    private func scheduleOCR(for item: ClipboardItem) {
        guard ocrEnabled, item.needsOCR, !ocrQueued.contains(item.id) else { return }
        ocrQueued.insert(item.id)
        let id = item.id
        let store = self.store
        let memory = memoryBlobs[id]
        ocr.enqueue(loadPNG: {
            store?.loadBlob(id: id, kind: .payload) ?? memory
        }, completion: { [weak self] outcome in
            self?.finishOCR(id: id, outcome: outcome)
        })
    }

    private func finishOCR(id: UUID, outcome: ClipboardOCRService.Outcome) {
        // 已被删除 / 清理 / 清空的记录：结果丢弃
        guard ocrQueued.remove(id) != nil else { return }
        switch outcome {
        case .cancelled:
            return
        case .failed:
            guard history.item(id: id) != nil else { return }
            history.markOCRFailed(id: id)
        case .text(let text):
            guard history.applyOCR(id: id, text: text) else { return }
        }
        scheduleSave()
        notify()
    }

    // MARK: - 读取

    private func payload(for item: ClipboardItem) -> Data? {
        store?.loadBlob(id: item.id, kind: .payload) ?? memoryBlobs[item.id]
    }

    /// 写回剪贴板时使用的完整内容；数据丢失时返回 nil。
    func pasteboardContent(for item: ClipboardItem) -> PasteboardSnapshot? {
        switch item.kind {
        case .text:
            let full = item.hasTextBlob ? payload(for: item).flatMap { String(data: $0, encoding: .utf8) } : item.text
            return PasteboardReader.pasteboardContent(for: item, fullText: full, png: nil)
        case .image:
            return PasteboardReader.pasteboardContent(for: item, fullText: nil, png: payload(for: item))
        case .files:
            return PasteboardReader.pasteboardContent(for: item, fullText: nil, png: nil)
        }
    }

    /// 图片识别出的文字作为纯文本写回剪贴板的内容。
    func ocrTextContent(for item: ClipboardItem) -> PasteboardSnapshot? {
        guard let text = item.ocrText, !text.isEmpty else { return nil }
        return PasteboardReader.textContent(text)
    }

    /// 缩略图：优先读加密的缩略图 blob（只解码小图），缓存在内存中。
    func thumbnail(for item: ClipboardItem) -> NSImage? {
        guard item.kind == .image else { return nil }
        if let cached = thumbnails.object(forKey: item.id as NSUUID) { return cached }
        var data = store?.loadBlob(id: item.id, kind: .thumbnail)
        // 旧版本生成的缩略图较小（96px），或者缩略图缺失：从原图重新生成一次并保存
        if data.flatMap({ NSBitmapImageRep(data: $0) }).map({ max($0.pixelsWide, $0.pixelsHigh) < 160 && max(item.imageWidth ?? 0, item.imageHeight ?? 0) >= 160 }) ?? true,
           let png = payload(for: item),
           let regenerated = PasteboardReader.thumbnailPNG(from: png, maxPixels: Self.thumbnailMaxPixels) {
            data = regenerated
            try? store?.saveBlob(regenerated, id: item.id, kind: .thumbnail)
        }
        guard let data, let image = NSImage(data: data) else { return nil }
        thumbnails.setObject(image, forKey: item.id as NSUUID)
        return image
    }

    func appIcon(bundleID: String?) -> NSImage? {
        guard let bundleID else { return nil }
        if let icon = appIcons[bundleID] { return icon }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 16, height: 16)
        appIcons[bundleID] = icon
        return icon
    }

    // MARK: - 操作

    /// 写入剪贴板并告知追踪器（不会产生新记录）。返回写入后的 changeCount。
    @discardableResult
    func writeToPasteboard(_ content: PasteboardSnapshot) -> Int {
        let cc = pasteboard.write(content)
        noteSelfWrite(changeCount: cc)
        return cc
    }

    /// "仅复制"：内容留在剪贴板，记录移到最前（不新建记录）。
    @discardableResult
    func copyOnly(_ item: ClipboardItem) -> Bool {
        pollNow()
        guard let content = pasteboardContent(for: item) else { return false }
        writeToPasteboard(content)
        history.moveToTop(id: item.id)
        scheduleSave()
        notify()
        return true
    }

    /// "复制识别的文字"：只把文字放进剪贴板，不新建、不移动记录。
    @discardableResult
    func copyOCRText(_ item: ClipboardItem) -> Bool {
        pollNow()
        guard let content = ocrTextContent(for: item) else { return false }
        writeToPasteboard(content)
        return true
    }

    func togglePin(_ item: ClipboardItem) {
        history.togglePin(id: item.id)
        scheduleSave()
        notify()
    }

    func delete(_ item: ClipboardItem) {
        guard let removed = history.remove(id: item.id) else { return }
        removeBlobs(removed)
        scheduleSave()
        notify()
    }

    // MARK: - 持久化

    private func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.saveNow() }
        }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func saveNow() {
        guard let store else { return }
        do {
            try store.saveIndex(history.items)
        } catch {
            NSLog("%@", "我的工具[剪贴板] 保存索引失败：\(error)")
        }
    }

    private func notify() {
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }
}
