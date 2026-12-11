import AppKit
import SoketCore

enum ClipboardPickerAction: Equatable, CaseIterable {
    case paste, copy, pasteOCRText, copyOCRText, togglePin, delete

    /// 执行后是否关闭面板
    var closesPanel: Bool {
        switch self {
        case .paste, .copy, .pasteOCRText, .copyOCRText: return true
        case .togglePin, .delete: return false
        }
    }
}

@MainActor
protocol ClipboardPickerDataSource: AnyObject {
    var pickerItems: [ClipboardItem] { get }
    var isRecordingPaused: Bool { get }
    /// "共 N 条 · 图片 X MB"
    var storageSummary: String { get }
    var isOCREnabled: Bool { get }
    func isOCRPending(_ item: ClipboardItem) -> Bool
    func thumbnail(for item: ClipboardItem) -> NSImage?
    func appIcon(bundleID: String?) -> NSImage?
    /// 关闭面板类的动作在面板关闭之后调用；togglePin / delete 时面板保持打开。
    func picker(didChoose action: ClipboardPickerAction, item: ClipboardItem)
}

/// 不激活 App 的浮动面板：可以成为 key window 接收键盘输入，但前台 App 保持不变，模拟的 ⌘V 会落到它上面。
final class ClipboardPickerPanel: NSPanel {
    var keyHandler: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, let keyHandler, keyHandler(event) { return }
        super.sendEvent(event)
    }
}

@MainActor
final class ClipboardPickerController: NSObject, NSTableViewDataSource, NSTableViewDelegate,
    NSSearchFieldDelegate, NSWindowDelegate, NSMenuDelegate
{
    static let panelSize = NSSize(width: 420, height: 520)

    weak var dataSource: ClipboardPickerDataSource?
    let panel: ClipboardPickerPanel
    let searchField = NSSearchField()
    let filterControl = NSSegmentedControl(labels: ClipboardFilter.allCases.map(\.title), trackingMode: .selectOne, target: nil, action: nil)
    let tableView = NSTableView()
    let emptyLabel = NSTextField(labelWithString: "")
    let usageLabel = NSTextField(labelWithString: "")
    let footerLabel = NSTextField(labelWithString: "")
    private(set) var model = ClipboardListModel(items: [], query: "")
    /// 当前筛选。本次运行期间记住上次的选择（重新打开面板不重置），App 重启后回到"全部"。
    private(set) var filter: ClipboardFilter = .all
    private var outsideClickMonitor: Any?
    private var isMenuOpen = false
    private var changeObserver: NSObjectProtocol?

    var isVisible: Bool { panel.isVisible }
    var selectedItem: ClipboardItem? { model.item(at: tableView.selectedRow) }

    init(dataSource: ClipboardPickerDataSource) {
        self.dataSource = dataSource
        panel = ClipboardPickerPanel(
            contentRect: NSRect(origin: .zero, size: Self.panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        super.init()
        configurePanel()
        buildContent()
    }

    // MARK: - 构建界面

    private func configurePanel() {
        panel.level = .popUpMenu
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = false
        panel.animationBehavior = .utilityWindow
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.delegate = self
        panel.keyHandler = { [weak self] event in
            MainActor.assumeIsolated { self?.handleKey(event) ?? false }
        }
    }

    private func buildContent() {
        let effect = NSVisualEffectView(frame: NSRect(origin: .zero, size: Self.panelSize))
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.masksToBounds = true
        effect.autoresizingMask = [.width, .height]
        panel.contentView = effect

        searchField.placeholderString = L("搜索剪贴板历史")
        searchField.font = .systemFont(ofSize: 14)
        searchField.focusRingType = .none
        searchField.delegate = self
        searchField.sendsSearchStringImmediately = true
        searchField.translatesAutoresizingMaskIntoConstraints = false

        filterControl.selectedSegment = filter.rawValue
        filterControl.segmentStyle = .rounded
        filterControl.controlSize = .small
        filterControl.target = self
        filterControl.action = #selector(filterChanged)
        filterControl.refusesFirstResponder = true
        filterControl.toolTip = L("⌘← / ⌘→ 或 Tab 切换")
        filterControl.translatesAutoresizingMaskIntoConstraints = false

        tableView.headerView = nil
        tableView.style = .plain
        tableView.backgroundColor = .clear
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.selectionHighlightStyle = .regular
        tableView.allowsEmptySelection = true
        tableView.allowsMultipleSelection = false
        tableView.focusRingType = .none
        tableView.refusesFirstResponder = true
        let column = NSTableColumn(identifier: .init("main"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowClicked)
        let menu = NSMenu()
        menu.delegate = self
        tableView.menu = menu

        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 2, left: 0, bottom: 2, right: 0)
        scroll.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel.font = .systemFont(ofSize: 14)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        usageLabel.font = .systemFont(ofSize: 11)
        usageLabel.textColor = .secondaryLabelColor
        usageLabel.lineBreakMode = .byTruncatingTail
        usageLabel.translatesAutoresizingMaskIntoConstraints = false

        footerLabel.font = .systemFont(ofSize: 11)
        footerLabel.textColor = .tertiaryLabelColor
        footerLabel.lineBreakMode = .byTruncatingTail
        footerLabel.translatesAutoresizingMaskIntoConstraints = false

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        for v in [searchField, filterControl, separator, scroll, emptyLabel, usageLabel, footerLabel] as [NSView] { effect.addSubview(v) }
        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: effect.topAnchor, constant: 12),
            searchField.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 12),
            searchField.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -12),
            filterControl.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 8),
            filterControl.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 12),
            filterControl.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -12),
            separator.topAnchor.constraint(equalTo: filterControl.bottomAnchor, constant: 8),
            separator.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -6),
            scroll.bottomAnchor.constraint(equalTo: usageLabel.topAnchor, constant: -6),
            usageLabel.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 14),
            usageLabel.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -14),
            usageLabel.bottomAnchor.constraint(equalTo: footerLabel.topAnchor, constant: -2),
            emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            footerLabel.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 14),
            footerLabel.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -14),
            footerLabel.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -8),
        ])
    }

    // MARK: - 显示 / 关闭

    /// 每次打开前的状态重置：清空搜索，保留本次运行中上次使用的筛选。
    func resetForShow() {
        searchField.stringValue = ""
        reload(preservingSelection: false)
    }

    func show() {
        resetForShow()

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(origin: .zero, size: Self.panelSize)
        panel.setFrame(PanelPlacement.frameNearCursor(size: Self.panelSize, cursor: mouse, visibleFrame: visible), display: true)

        panel.orderFrontRegardless()
        panel.makeKey()
        panel.makeFirstResponder(searchField)
        panel.invalidateShadow()
        installOutsideClickMonitor()
        changeObserver = NotificationCenter.default.addObserver(
            forName: ClipboardManager.didChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isVisible else { return }
                self.reload(preservingSelection: true)
            }
        }
    }

    func close() {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        outsideClickMonitor = nil
        if let changeObserver { NotificationCenter.default.removeObserver(changeObserver) }
        changeObserver = nil
        panel.orderOut(nil)
    }

    private func installOutsideClickMonitor() {
        guard outsideClickMonitor == nil else { return }
        // 全局鼠标监听不需要辅助功能权限（只有全局键盘监听需要）
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        guard !isMenuOpen else { return }
        close()
    }

    // MARK: - 数据

    func reload(preservingSelection: Bool) {
        let previous = preservingSelection ? selectedItem?.id : nil
        let previousRow = tableView.selectedRow
        filterControl.selectedSegment = filter.rawValue
        model = ClipboardListModel(items: dataSource?.pickerItems ?? [], query: searchField.stringValue, filter: filter)
        tableView.reloadData()

        var row: Int?
        if let previous { row = model.row(of: previous) }
        if row == nil, preservingSelection, previousRow >= 0, !model.rows.isEmpty {
            // 删除后选中原位置附近的记录：优先下方，没有则上方
            let start = min(previousRow, model.rows.count - 1)
            row = (start..<model.rows.count).first(where: model.isSelectable)
                ?? (0..<start).reversed().first(where: model.isSelectable)
        }
        select(row: row ?? model.firstSelectableRow)

        let paused = dataSource?.isRecordingPaused ?? false
        if let message = model.emptyMessage(isPaused: paused) {
            emptyLabel.stringValue = message
            emptyLabel.isHidden = false
        } else {
            emptyLabel.isHidden = true
        }
        var usage = dataSource?.storageSummary ?? ""
        if paused && model.itemCount > 0 { usage += L(" · 记录已暂停") }
        usageLabel.stringValue = usage
        footerLabel.stringValue = (dataSource?.isOCREnabled ?? false)
            ? L("↩ 粘贴  ⌥↩ 粘贴识别的文字  ⇧↩ 仅复制  ⌘P 固定  ⌫ 删除")
            : L("↩ 粘贴  ⇧↩ 仅复制  ⌘P 固定  ⌫ 删除  esc 关闭")
    }

    func select(row: Int?) {
        guard let row, model.isSelectable(row) else {
            tableView.deselectAll(nil)
            return
        }
        tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        tableView.scrollRowToVisible(row)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { model.rows.count }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { !model.isSelectable(row) }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { model.isSelectable(row) }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        switch model.rows[row] {
        case .header: return 24
        case .item(let item, _): return item.kind == .image ? 80 : 58
        }
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        model.isSelectable(row) ? ClipboardPickerRowView() : nil
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch model.rows[row] {
        case .header(let title):
            let id = NSUserInterfaceItemIdentifier("header")
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? ClipboardHeaderCell ?? ClipboardHeaderCell()
            cell.identifier = id
            cell.label.stringValue = title
            return cell
        case .item(let item, let shortcut) where item.kind == .image:
            let id = NSUserInterfaceItemIdentifier("image")
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? ClipboardImageCell ?? ClipboardImageCell()
            cell.identifier = id
            let ocrEnabled = dataSource?.isOCREnabled ?? false
            cell.configure(item: item, shortcut: shortcut,
                           thumbnail: dataSource?.thumbnail(for: item),
                           appIcon: dataSource?.appIcon(bundleID: item.sourceBundleID),
                           ocrLine: ocrEnabled ? item.ocrFirstLine : nil,
                           ocrPending: ocrEnabled && (dataSource?.isOCRPending(item) ?? false))
            return cell
        case .item(let item, let shortcut):
            let id = NSUserInterfaceItemIdentifier("item")
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? ClipboardItemCell ?? ClipboardItemCell()
            cell.identifier = id
            cell.configure(item: item, shortcut: shortcut,
                           thumbnail: dataSource?.thumbnail(for: item),
                           appIcon: dataSource?.appIcon(bundleID: item.sourceBundleID))
            return cell
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        reload(preservingSelection: false)
    }

    @objc private func filterChanged() {
        setFilter(ClipboardFilter(rawValue: filterControl.selectedSegment) ?? .all)
    }

    func setFilter(_ newFilter: ClipboardFilter) {
        filter = newFilter
        reload(preservingSelection: false)
    }

    // MARK: - 操作

    @objc private func rowClicked() {
        let row = tableView.clickedRow
        guard row >= 0, model.isSelectable(row) else { return }
        select(row: row)
        perform(.paste, row: row)
    }

    func perform(_ action: ClipboardPickerAction, row: Int?) {
        guard let row, let item = model.item(at: row) else {
            NSSound.beep()
            return
        }
        if (action == .pasteOCRText || action == .copyOCRText) && !hasOCRText(item) {
            NSSound.beep()
            return
        }
        if action.closesPanel {
            close()
            dataSource?.picker(didChoose: action, item: item)
        } else {
            dataSource?.picker(didChoose: action, item: item)
            reload(preservingSelection: true)
        }
    }

    private func hasOCRText(_ item: ClipboardItem) -> Bool {
        (dataSource?.isOCREnabled ?? false) && item.kind == .image && !(item.ocrText ?? "").isEmpty
    }

    /// 面板内的键盘处理。返回 true 表示已处理。
    func handleKey(_ event: NSEvent) -> Bool {
        // 输入法正在组字时，方向键/回车交给输入法
        if let editor = panel.firstResponder as? NSTextView, editor.hasMarkedText() { return false }

        let code = UInt32(event.keyCode)
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let selected = tableView.selectedRow >= 0 ? tableView.selectedRow : nil

        // ⌘, 打开设置
        if flags == .command, event.charactersIgnoringModifiers == "," {
            close()
            AppDelegate.showSettings()
            return true
        }

        switch code {
        case KeyCodes.escape:
            close()
            return true
        case KeyCodes.downArrow where flags.subtracting(.shift).isEmpty:
            select(row: model.move(from: selected, by: 1))
            return true
        case KeyCodes.upArrow where flags.subtracting(.shift).isEmpty:
            select(row: model.move(from: selected, by: -1))
            return true
        case KeyCodes.returnKey, KeyCodes.keypadEnter:
            if flags.contains(.option) {
                perform(.pasteOCRText, row: selected)
            } else {
                perform(flags.contains(.shift) ? .copy : .paste, row: selected)
            }
            return true
        case KeyCodes.tab where flags.subtracting(.shift).isEmpty:
            setFilter(filter.shifted(by: flags.contains(.shift) ? -1 : 1))
            return true
        case KeyCodes.leftArrow where flags == .command:
            setFilter(filter.shifted(by: -1))
            return true
        case KeyCodes.rightArrow where flags == .command:
            setFilter(filter.shifted(by: 1))
            return true
        default:
            break
        }

        if flags == .command {
            if let n = KeyCodes.digit(for: code) {
                if let item = model.item(forShortcut: n), let row = model.row(of: item.id) {
                    select(row: row)
                    perform(.paste, row: row)
                } else {
                    NSSound.beep()
                }
                return true
            }
            switch code {
            case KeyCodes.c:
                perform(.copy, row: selected)
                return true
            case KeyCodes.p:
                perform(.togglePin, row: selected)
                return true
            case KeyCodes.delete:
                perform(.delete, row: selected)
                return true
            default:
                return false
            }
        }

        if code == KeyCodes.delete, flags.isEmpty, searchField.stringValue.isEmpty {
            perform(.delete, row: selected)
            return true
        }
        return false
    }

    // MARK: - 右键菜单

    func menuNeedsUpdate(_ menu: NSMenu) {
        let row = tableView.clickedRow
        if model.isSelectable(row) { select(row: row) }
        buildContextMenu(menu, row: row)
    }

    /// 某一行的右键菜单内容（单独拆出便于离屏测试）。
    func buildContextMenu(_ menu: NSMenu, row: Int) {
        menu.removeAllItems()
        guard let item = model.item(at: row) else { return }
        func add(_ title: String, _ action: ClipboardPickerAction) {
            let mi = NSMenuItem(title: title, action: #selector(contextAction(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = ["row": row, "action": String(describing: action)]
            menu.addItem(mi)
        }
        add(item.kind == .image ? L("粘贴图片") : L("粘贴"), .paste)
        add(L("仅复制"), .copy)
        if hasOCRText(item) {
            menu.addItem(.separator())
            add(L("粘贴识别的文字"), .pasteOCRText)
            add(L("复制识别的文字"), .copyOCRText)
        }
        menu.addItem(.separator())
        add(item.isPinned ? L("取消固定") : L("固定"), .togglePin)
        menu.addItem(.separator())
        add(L("删除"), .delete)
    }

    func menuWillOpen(_ menu: NSMenu) { isMenuOpen = true }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
        // 菜单关闭后把键盘焦点还给面板
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isVisible else { return }
                self.panel.makeKey()
            }
        }
    }

    @objc private func contextAction(_ sender: NSMenuItem) {
        guard let info = sender.representedObject as? [String: Any],
              let row = info["row"] as? Int, let name = info["action"] as? String else { return }
        guard let action = ClipboardPickerAction.allCases.first(where: { String(describing: $0) == name }) else { return }
        perform(action, row: row)
    }
}

// MARK: - 行视图

/// 选中色始终使用强调色（面板不激活 App，默认会显示成灰色）。
final class ClipboardPickerRowView: NSTableRowView {
    override var isEmphasized: Bool {
        get { true }
        set {}
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        NSColor.controlAccentColor.withAlphaComponent(0.9).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 1), xRadius: 7, yRadius: 7).fill()
    }
}

final class ClipboardHeaderCell: NSTableCellView {
    let label = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
}

final class ClipboardItemCell: NSTableCellView {
    let iconView = NSImageView()
    let titleLabel = NSTextField(wrappingLabelWithString: "")
    let appIconView = NSImageView()
    let metaLabel = NSTextField(labelWithString: "")
    let shortcutLabel = NSTextField(labelWithString: "")
    let pinView = NSImageView()

    init() {
        super.init(frame: .zero)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.wantsLayer = true
        iconView.layer?.cornerRadius = 4
        iconView.layer?.masksToBounds = true

        titleLabel.font = .systemFont(ofSize: 13)
        titleLabel.maximumNumberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.cell?.truncatesLastVisibleLine = true
        titleLabel.preferredMaxLayoutWidth = 300
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        appIconView.imageScaling = .scaleProportionallyUpOrDown
        metaLabel.font = .systemFont(ofSize: 11)
        metaLabel.lineBreakMode = .byTruncatingTail

        shortcutLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        shortcutLabel.alignment = .right
        shortcutLabel.setContentHuggingPriority(.required, for: .horizontal)
        shortcutLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        pinView.image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: L("已固定"))
        pinView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .regular)

        for v in [iconView, titleLabel, appIconView, metaLabel, shortcutLabel, pinView] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 34),
            iconView.heightAnchor.constraint(equalToConstant: 34),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: pinView.leadingAnchor, constant: -6),

            appIconView.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            appIconView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            appIconView.widthAnchor.constraint(equalToConstant: 14),
            appIconView.heightAnchor.constraint(equalToConstant: 14),
            metaLabel.leadingAnchor.constraint(equalTo: appIconView.trailingAnchor, constant: 4),
            metaLabel.centerYAnchor.constraint(equalTo: appIconView.centerYAnchor),
            metaLabel.trailingAnchor.constraint(lessThanOrEqualTo: shortcutLabel.leadingAnchor, constant: -6),

            shortcutLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            shortcutLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            shortcutLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 24),
            pinView.trailingAnchor.constraint(equalTo: shortcutLabel.leadingAnchor, constant: -4),
            pinView.centerYAnchor.constraint(equalTo: centerYAnchor),
            pinView.widthAnchor.constraint(equalToConstant: 12),
        ])
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(item: ClipboardItem, shortcut: Int?, thumbnail: NSImage?, appIcon: NSImage?) {
        let title = item.previewText
        titleLabel.stringValue = title.isEmpty ? L("（空白文本）") : title
        var meta: [String] = []
        if let name = item.sourceAppName { meta.append(name) }
        meta.append(RelativeTime.string(for: item.updatedAt))
        metaLabel.stringValue = meta.joined(separator: " · ")
        appIconView.image = appIcon
        appIconView.isHidden = appIcon == nil
        shortcutLabel.stringValue = shortcut.map { "⌘\($0)" } ?? ""
        pinView.isHidden = !item.isPinned

        switch item.kind {
        case .image:
            iconView.image = thumbnail ?? NSImage(systemSymbolName: "photo", accessibilityDescription: L("图片"))
        case .files:
            if let first = item.filePaths?.first, FileManager.default.fileExists(atPath: first) {
                iconView.image = NSWorkspace.shared.icon(forFile: first)
            } else {
                iconView.image = NSImage(systemSymbolName: "doc", accessibilityDescription: L("文件"))
            }
        case .text:
            iconView.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: L("文本"))
        }
        setAccessibilityLabel(title)
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyColors() }
    }

    private func applyColors() {
        let emphasized = backgroundStyle == .emphasized
        titleLabel.textColor = emphasized ? .white : .labelColor
        metaLabel.textColor = emphasized ? NSColor.white.withAlphaComponent(0.8) : .secondaryLabelColor
        shortcutLabel.textColor = emphasized ? NSColor.white.withAlphaComponent(0.85) : .tertiaryLabelColor
        pinView.contentTintColor = emphasized ? .white : .secondaryLabelColor
        iconView.contentTintColor = emphasized ? .white : .secondaryLabelColor
    }
}

/// 图片行：较大的缩略图 + 识别文字首行 + 像素尺寸 / 文件大小 + 来源与时间。
final class ClipboardImageCell: NSTableCellView {
    static let thumbnailHeight: CGFloat = 64
    static let thumbnailMaxWidth: CGFloat = 110

    let thumbView = NSImageView()
    let ocrLabel = NSTextField(labelWithString: "")
    let sizeLabel = NSTextField(labelWithString: "")
    let appIconView = NSImageView()
    let metaLabel = NSTextField(labelWithString: "")
    let shortcutLabel = NSTextField(labelWithString: "")
    let pinView = NSImageView()
    private var thumbWidth: NSLayoutConstraint!

    init() {
        super.init(frame: .zero)
        thumbView.imageScaling = .scaleProportionallyUpOrDown
        thumbView.wantsLayer = true
        thumbView.layer?.cornerRadius = 6
        thumbView.layer?.masksToBounds = true
        thumbView.layer?.borderWidth = 1
        thumbView.layer?.borderColor = NSColor.separatorColor.cgColor

        ocrLabel.font = .systemFont(ofSize: 12)
        ocrLabel.lineBreakMode = .byTruncatingTail
        ocrLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sizeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        sizeLabel.lineBreakMode = .byTruncatingTail
        appIconView.imageScaling = .scaleProportionallyUpOrDown
        metaLabel.font = .systemFont(ofSize: 11)
        metaLabel.lineBreakMode = .byTruncatingTail
        metaLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        shortcutLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        shortcutLabel.alignment = .right
        shortcutLabel.setContentHuggingPriority(.required, for: .horizontal)
        shortcutLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        pinView.image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: L("已固定"))
        pinView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .regular)

        for v in [thumbView, ocrLabel, sizeLabel, appIconView, metaLabel, shortcutLabel, pinView] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        thumbWidth = thumbView.widthAnchor.constraint(equalToConstant: Self.thumbnailHeight)
        NSLayoutConstraint.activate([
            thumbView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            thumbView.centerYAnchor.constraint(equalTo: centerYAnchor),
            thumbView.heightAnchor.constraint(equalToConstant: Self.thumbnailHeight),
            thumbWidth,

            sizeLabel.leadingAnchor.constraint(equalTo: thumbView.trailingAnchor, constant: 10),
            sizeLabel.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            sizeLabel.trailingAnchor.constraint(lessThanOrEqualTo: pinView.leadingAnchor, constant: -6),

            ocrLabel.leadingAnchor.constraint(equalTo: sizeLabel.leadingAnchor),
            ocrLabel.topAnchor.constraint(equalTo: sizeLabel.bottomAnchor, constant: 3),
            ocrLabel.trailingAnchor.constraint(lessThanOrEqualTo: shortcutLabel.leadingAnchor, constant: -6),

            appIconView.leadingAnchor.constraint(equalTo: sizeLabel.leadingAnchor),
            appIconView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            appIconView.widthAnchor.constraint(equalToConstant: 14),
            appIconView.heightAnchor.constraint(equalToConstant: 14),
            metaLabel.leadingAnchor.constraint(equalTo: appIconView.trailingAnchor, constant: 4),
            metaLabel.centerYAnchor.constraint(equalTo: appIconView.centerYAnchor),
            metaLabel.trailingAnchor.constraint(lessThanOrEqualTo: shortcutLabel.leadingAnchor, constant: -6),

            shortcutLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            shortcutLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            shortcutLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 24),
            pinView.trailingAnchor.constraint(equalTo: shortcutLabel.leadingAnchor, constant: -4),
            pinView.centerYAnchor.constraint(equalTo: centerYAnchor),
            pinView.widthAnchor.constraint(equalToConstant: 12),
        ])
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// ocrLine: 识别文字首行（nil 表示没有文字或未开启识别）；ocrPending: 正在识别。
    func configure(item: ClipboardItem, shortcut: Int?, thumbnail: NSImage?, appIcon: NSImage?,
                   ocrLine: String?, ocrPending: Bool) {
        thumbView.image = thumbnail ?? NSImage(systemSymbolName: "photo", accessibilityDescription: L("图片"))
        // 缩略图按原图比例确定宽度（高度固定），过宽的截图限制最大宽度
        if let w = item.imageWidth, let h = item.imageHeight, w > 0, h > 0 {
            let ratio = CGFloat(w) / CGFloat(h)
            thumbWidth.constant = min(Self.thumbnailMaxWidth, max(36, Self.thumbnailHeight * ratio))
        } else {
            thumbWidth.constant = Self.thumbnailHeight
        }

        var sizeParts: [String] = []
        if let w = item.imageWidth, let h = item.imageHeight { sizeParts.append("\(w)×\(h)") }
        sizeParts.append(ByteSize.fileString(item.byteCount))
        sizeLabel.stringValue = sizeParts.joined(separator: " · ")

        if ocrPending {
            ocrLabel.stringValue = L("识别中…")
            ocrLabel.isHidden = false
        } else if let ocrLine {
            ocrLabel.stringValue = ocrLine
            ocrLabel.isHidden = false
        } else {
            ocrLabel.stringValue = ""
            ocrLabel.isHidden = true
        }

        var meta: [String] = []
        if let name = item.sourceAppName { meta.append(name) }
        meta.append(RelativeTime.string(for: item.updatedAt))
        metaLabel.stringValue = meta.joined(separator: " · ")
        appIconView.image = appIcon
        appIconView.isHidden = appIcon == nil
        shortcutLabel.stringValue = shortcut.map { "⌘\($0)" } ?? ""
        pinView.isHidden = !item.isPinned
        setAccessibilityLabel(L("图片") + " \(sizeLabel.stringValue) \(ocrLine ?? "")")
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyColors() }
    }

    private func applyColors() {
        let emphasized = backgroundStyle == .emphasized
        sizeLabel.textColor = emphasized ? .white : .labelColor
        ocrLabel.textColor = emphasized ? NSColor.white.withAlphaComponent(0.85) : .secondaryLabelColor
        metaLabel.textColor = emphasized ? NSColor.white.withAlphaComponent(0.8) : .secondaryLabelColor
        shortcutLabel.textColor = emphasized ? NSColor.white.withAlphaComponent(0.85) : .tertiaryLabelColor
        pinView.contentTintColor = emphasized ? .white : .secondaryLabelColor
        thumbView.contentTintColor = emphasized ? .white : .secondaryLabelColor
    }
}
