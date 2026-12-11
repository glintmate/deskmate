import AppKit
import SoketCore

/// 剪贴板历史功能的总入口：记录、选择器面板、粘贴。
@MainActor
final class ClipboardCoordinator: ClipboardPickerDataSource {
    let manager = ClipboardManager()
    private lazy var paster = ClipboardPaster(manager: manager)
    private lazy var picker = ClipboardPickerController(dataSource: self)

    /// 换界面语言：剪贴板面板下次打开时用新语言重建。
    func languageDidChange() {
        picker = ClipboardPickerController(dataSource: self)
    }

    func start() {
        manager.start()
    }

    func togglePicker() {
        if picker.isVisible {
            picker.close()
        } else {
            picker.show()
        }
    }

    var isPaused: Bool {
        get { manager.isPaused }
        set { manager.isPaused = newValue }
    }

    // MARK: - 手动清理

    enum CleanupRequest {
        case all, images, olderThan7Days
    }

    /// 弹出确认框（显示将删除的条数和释放的空间），确认后执行清理。
    func confirmCleanup(_ request: CleanupRequest) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("清空"))
        alert.addButton(withTitle: L("取消"))
        alert.buttons.first?.hasDestructiveAction = true

        func describe(_ items: [ClipboardItem]) -> String {
            let bytes = ClipboardUsage(items: items).blobBytes
            return bytes > 0 ? L("%@ 条记录，释放约 %@", "\(items.count)", ByteSize.string(bytes)) : L("%@ 条记录", "\(items.count)")
        }

        let cleanup: ClipboardCleanup
        var keepPinnedBox: NSButton?
        switch request {
        case .all:
            let unpinned = manager.cleanupCandidates(.all(keepPinned: true))
            let everything = manager.cleanupCandidates(.all(keepPinned: false))
            guard !everything.isEmpty else { return showNothingToClean() }
            alert.messageText = L("清空剪贴板历史？")
            alert.informativeText = """
            保留已固定的条目：将删除 \(describe(unpinned))。
            不保留：将删除全部 \(describe(everything))，并删除本地加密文件。

            此操作无法撤销，当前剪贴板中的内容不受影响。
            """
            let box = NSButton(checkboxWithTitle: L("保留已固定的条目"), target: nil, action: nil)
            box.state = .on
            alert.accessoryView = box
            keepPinnedBox = box
            cleanup = .all(keepPinned: true)
        case .images:
            let items = manager.cleanupCandidates(.images)
            guard !items.isEmpty else { return showNothingToClean() }
            alert.messageText = L("清空图片？")
            alert.informativeText = L("将删除 %@（已固定的图片会保留）。此操作无法撤销。", describe(items))
            cleanup = .images
        case .olderThan7Days:
            let items = manager.cleanupCandidates(.olderThan(days: 7))
            guard !items.isEmpty else { return showNothingToClean() }
            alert.messageText = L("清空 7 天以前的记录？")
            alert.informativeText = L("将删除 %@（按最后一次复制时间计算，已固定的会保留）。此操作无法撤销。", describe(items))
            cleanup = .olderThan(days: 7)
        }

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if let keepPinnedBox {
            manager.performCleanup(.all(keepPinned: keepPinnedBox.state == .on))
        } else {
            manager.performCleanup(cleanup)
        }
    }

    private func showNothingToClean() {
        let alert = NSAlert()
        alert.messageText = L("没有需要清理的记录")
        alert.addButton(withTitle: L("好"))
        alert.runModal()
    }

    // MARK: - ClipboardPickerDataSource

    var pickerItems: [ClipboardItem] { manager.history.items }
    var isRecordingPaused: Bool { manager.isPaused }
    var storageSummary: String { manager.usage.summary }
    var isOCREnabled: Bool { manager.ocrEnabled }
    func isOCRPending(_ item: ClipboardItem) -> Bool { manager.isOCRPending(item) }

    func thumbnail(for item: ClipboardItem) -> NSImage? { manager.thumbnail(for: item) }
    func appIcon(bundleID: String?) -> NSImage? { manager.appIcon(bundleID: bundleID) }

    func picker(didChoose action: ClipboardPickerAction, item: ClipboardItem) {
        switch action {
        case .paste:
            paster.paste(item)
        case .copy:
            if !manager.copyOnly(item) {
                HUDToast.shared.show(L("这条记录的内容已丢失"))
            }
        case .pasteOCRText:
            paster.pasteOCRText(of: item)
        case .copyOCRText:
            if !manager.copyOCRText(item) { NSSound.beep() }
        case .togglePin:
            manager.togglePin(item)
        case .delete:
            manager.delete(item)
        }
    }
}
