import AppKit
import SoketCore

/// 追问历史：本机 JSON 文件（~/Library/Application Support/soket/chat-history.json）。
@MainActor
final class ChatHistory {
    static let shared = ChatHistory()
    static let didChange = Notification.Name("ChatHistory.didChange")

    let store: ChatHistoryStore

    private init() {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/soket/chat-history.json")
        store = ChatHistoryStore(fileURL: url)
    }

    /// 保存一次会话（设置里关掉了历史时什么都不做）。
    func save(_ session: ChatSession) {
        guard SettingsStore.shared.translateChatHistory, !session.messages.isEmpty else { return }
        store.upsert(session)
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    func setTopic(_ topic: String, id: UUID) {
        store.setTopic(topic, id: id)
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    func setPinned(_ pinned: Bool, id: UUID) {
        store.setPinned(pinned, id: id)
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    func setCompaction(_ compaction: ChatCompaction?, id: UUID) {
        store.setCompaction(compaction, id: id)
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    func delete(id: UUID) {
        store.delete(id: id)
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    func clear() {
        store.clear()
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }
}

/// 追问历史窗口：左边搜索 + 会话列表，右边会话详情。
@MainActor
final class ChatHistoryWindowController: NSWindowController, NSWindowDelegate, NSMenuDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSTextFieldDelegate, NSTextViewDelegate {
    private static var instance: ChatHistoryWindowController?
    static var shared: ChatHistoryWindowController {
        if let instance { return instance }
        let created = ChatHistoryWindowController()
        instance = created
        return created
    }

    /// 换界面语言后重建（窗口开着就关掉，下次打开用新语言）。
    static func reset() {
        if let monitor = instance?.keyMonitor { NSEvent.removeMonitor(monitor) }
        instance?.answerTask?.cancel()
        instance?.window?.close()
        instance = nil
    }

    private let searchField = NSSearchField()
    private let table = NSTableView()
    private let detail = NSTextView()
    private let emptyLabel = NSTextField(labelWithString: "")
    private let deleteButton = NSButton()
    private let copyButton = NSButton()
    private let smallerButton = NSButton()
    private let largerButton = NSButton()
    private let sizeLabel = NSTextField(labelWithString: "")
    private let headerTitle = NSTextField(labelWithString: "")
    private let headerMeta = NSTextField(labelWithString: "")
    private let questionField = ChatInputField()
    private let sendButton = NSButton()
    private let errorLabel = NSTextField(labelWithString: "")
    private var inputBar = NSStackView()
    private var inputSeparator: NSView?
    private let split = NSSplitView()
    private var sidebar: NSView = NSView()
    /// 详情较长时浮在右下角：一键置顶 / 置底。
    private let jumpTopButton = FloatingIconButton(symbol: "arrow.up.to.line")
    private let jumpBottomButton = FloatingIconButton(symbol: "arrow.down.to.line")
    private var jumpBar = NSStackView()
    private let sidebarButton = NSButton()
    private var didPlaceDivider = false
    /// 列表的默认宽度和收起前的宽度。
    private static let sidebarDefaultWidth: CGFloat = 270
    private var sidebarWidth: CGFloat = sidebarDefaultWidth
    private let modelBar = ChatModelBar()
    /// 正在回答的会话（含已提问、未回答完的状态）和目前收到的部分回答。
    private var answering: (session: ChatSession, partial: ChatReply)?
    /// 正在压缩的会话。
    private var compactingID: UUID?
    private let hintLabel = NSTextField(labelWithString: "")
    private let hintButton = NSButton()
    private var hintBar = NSStackView()
    private let compactIconButton = NSButton()
    private let slashMenu = SlashCommandMenu()
    /// 点开了思考过程的消息（按消息序号；换会话时清空）。
    private var expandedReasoning: Set<Int> = []
    private var imageObserver: NSObjectProtocol?
    private var answerTask: Task<Void, Never>?
    /// 上次详情显示的会话：同一条重绘时保持滚动位置，换一条才回到顶部。
    private var shownID: UUID?
    private var scrollToEndOnce = false
    private var rows: [ChatSession] = []
    private var observer: NSObjectProtocol?
    private var keyMonitor: Any?

    nonisolated static let fontSizeRange: ClosedRange<Double> = 11...28
    nonisolated static let defaultFontSize: Double = 14
    private var fontSize: Double = SettingsStore.shared.chatHistoryFontSize

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.doesRelativeDateFormatting = true
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 560),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: true)
        window.title = L("追问历史")
        window.minSize = NSSize(width: 640, height: 380)
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("ChatHistoryWindow")
        super.init(window: window)
        window.delegate = self
        buildUI()
        imageObserver = NotificationCenter.default.addObserver(forName: ChatImageLoader.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.showDetail() }
        }
        observer = NotificationCenter.default.addObserver(forName: ChatHistory.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload(keepSelection: true) }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func show() {
        reload(keepSelection: true)
        if window?.isVisible != true { window?.center() }
        if let window { AppWindows.didShow(window) }
        window?.makeKeyAndOrderFront(nil)
        // 分隔条位置要在窗口排好版之后才设得上
        if !didPlaceDivider, !sidebar.isHidden {
            didPlaceDivider = true
            window?.layoutIfNeeded()
            split.setPosition(sidebarWidth, ofDividerAt: 0)
        }
        if table.selectedRow < 0, !rows.isEmpty {
            table.selectRowIndexes([0], byExtendingSelection: false)
        }
    }

    /// 收起 / 展开左边的会话列表（记住状态和宽度）。
    @objc private func toggleSidebar() {
        if sidebar.isHidden {
            sidebar.isHidden = false
            split.adjustSubviews()
            split.setPosition(sidebarWidth, ofDividerAt: 0)
        } else {
            sidebarWidth = max(220, min(380, sidebar.frame.width))
            sidebar.isHidden = true
            split.adjustSubviews()
        }
        didPlaceDivider = true
        UserDefaults.standard.set(sidebar.isHidden, forKey: "chatHistory.sidebarHidden")
    }

    /// 开发用：把窗口内容画成 PNG。
    func snapshot(to url: URL, input: String? = nil) {
        if let input {
            questionField.stringValue = input
            slashMenu.update(for: input)
            window?.contentView?.layoutSubtreeIfNeeded()
        }
        guard let view = window?.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }

    // MARK: - 界面

    private func buildUI() {
        guard let content = window?.contentView else { return }

        searchField.placeholderString = L("搜索原文、问题或回答")
        searchField.delegate = self
        searchField.sendsSearchStringImmediately = true
        searchField.target = self
        searchField.action = #selector(searchChanged)

        let column = NSTableColumn(identifier: .init("session"))
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 58
        table.style = .plain
        table.backgroundColor = .clear  // 底色由侧栏容器画（米白）
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.selectionHighlightStyle = .regular  // 选中、悬停的底色由 SessionRowView 自己画（浅灰圆角）
        table.dataSource = self
        table.delegate = self
        table.allowsEmptySelection = true
        let contextMenu = NSMenu()
        contextMenu.delegate = self
        table.menu = contextMenu
        let listScroll = NSScrollView()
        listScroll.documentView = table
        listScroll.hasVerticalScroller = true
        listScroll.drawsBackground = false

        let leftStack = NSStackView(views: [searchField, listScroll])
        leftStack.orientation = .vertical
        leftStack.spacing = 8
        leftStack.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 6)
        leftStack.translatesAutoresizingMaskIntoConstraints = false
        let left = SidebarBackground()
        left.addSubview(leftStack)
        NSLayoutConstraint.activate([
            leftStack.leadingAnchor.constraint(equalTo: left.leadingAnchor),
            leftStack.trailingAnchor.constraint(equalTo: left.trailingAnchor),
            leftStack.topAnchor.constraint(equalTo: left.topAnchor),
            leftStack.bottomAnchor.constraint(equalTo: left.bottomAnchor),
        ])
        sidebar = left
        left.setContentHuggingPriority(.defaultLow, for: .horizontal)

        detail.isEditable = false
        detail.isSelectable = true
        detail.drawsBackground = false
        detail.textContainerInset = NSSize(width: 18, height: 16)
        detail.isAutomaticLinkDetectionEnabled = false
        detail.delegate = self
        detail.linkTextAttributes = [.foregroundColor: NSColor.controlAccentColor, .cursor: NSCursor.pointingHand]
        detail.isVerticallyResizable = true
        detail.autoresizingMask = [.width]
        detail.textContainer?.widthTracksTextView = true
        let detailScroll = NSScrollView()
        detailScroll.documentView = detail
        detailScroll.hasVerticalScroller = true
        detailScroll.drawsBackground = false
        detailScroll.contentView.postsBoundsChangedNotifications = true
        // 宽度变了（拉窗口、收起列表）重排：靠右的气泡、图表宽度都跟着宽度算
        detailScroll.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(detailResized),
                                               name: NSView.frameDidChangeNotification, object: detailScroll)
        NotificationCenter.default.addObserver(self, selector: #selector(detailScrolled),
                                               name: NSView.boundsDidChangeNotification, object: detailScroll.contentView)
        jumpTopButton.toolTip = L("回到顶部")
        jumpTopButton.target = self
        jumpTopButton.action = #selector(jumpToTop)
        jumpBottomButton.toolTip = L("跳到底部")
        jumpBottomButton.target = self
        jumpBottomButton.action = #selector(jumpToBottom)
        jumpBar = NSStackView(views: [jumpTopButton, jumpBottomButton])
        jumpBar.orientation = .vertical
        jumpBar.spacing = 8
        jumpBar.translatesAutoresizingMaskIntoConstraints = false

        // ── 顶栏：会话标题 + 时间/模型，右边字号、复制、删除 ──
        for (button, symbol, tip, action) in [
            (copyButton, "doc.on.doc", L("复制整段会话"), #selector(copySession)),
            (deleteButton, "trash", L("删除这条会话"), #selector(deleteSession)),
        ] {
            button.isBordered = false
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
            button.contentTintColor = .secondaryLabelColor
            button.toolTip = tip
            button.target = self
            button.action = action
        }
        for (button, title, tip, action) in [
            (smallerButton, "A", L("缩小字号（⌘−）"), #selector(fontSmaller)),
            (largerButton, "A", L("放大字号（⌘+）"), #selector(fontLarger)),
        ] {
            button.isBordered = false
            button.title = title
            button.font = .systemFont(ofSize: button === largerButton ? 16 : 11, weight: .medium)
            button.contentTintColor = .secondaryLabelColor
            button.toolTip = tip
            button.target = self
            button.action = action
        }
        sizeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        sizeLabel.textColor = .tertiaryLabelColor
        sizeLabel.toolTip = L("恢复默认字号（⌘0）")
        sizeLabel.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(fontReset)))
        let fontGroup = NSStackView(views: [smallerButton, sizeLabel, largerButton])
        fontGroup.spacing = 2
        fontGroup.alignment = .firstBaseline

        headerTitle.font = .systemFont(ofSize: 14, weight: .semibold)
        headerTitle.lineBreakMode = .byTruncatingTail
        headerTitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        headerMeta.font = .systemFont(ofSize: 11)
        headerMeta.textColor = .secondaryLabelColor
        headerMeta.lineBreakMode = .byTruncatingTail
        headerMeta.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let titles = NSStackView(views: [headerTitle, headerMeta])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = 1
        titles.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let divider = NSBox()
        divider.boxType = .separator
        let tools = NSStackView(views: [fontGroup, divider, copyButton, deleteButton])
        tools.spacing = 10
        divider.heightAnchor.constraint(equalToConstant: 14).isActive = true
        sidebarButton.isBordered = false
        sidebarButton.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: L("显示或隐藏会话列表"))?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
        sidebarButton.contentTintColor = .secondaryLabelColor
        sidebarButton.toolTip = L("显示或隐藏会话列表（⌃⌘S）")
        sidebarButton.target = self
        sidebarButton.action = #selector(toggleSidebar)
        sidebarButton.setContentHuggingPriority(.required, for: .horizontal)
        let header = NSStackView(views: [sidebarButton, titles, NSView(), tools])
        header.spacing = 12
        header.edgeInsets = NSEdgeInsets(top: 12, left: 20, bottom: 10, right: 16)

        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center

        // ── 底部输入卡片：推荐追问 / 错误提示 / 圆角卡片（输入框 + 模型、思考、发送） ──
        questionField.placeholderString = L("追问…（回车发送）")
        questionField.font = .systemFont(ofSize: 14)
        // 输入框长高时详情区变矮：原来停在底部的话继续停在底部，不会把最新的回答挤出视野
        questionField.onHeightChange = { [weak self] in
            guard let self, let clip = self.detail.enclosingScrollView?.contentView else { return }
            let atBottom = clip.bounds.maxY >= self.detail.frame.height - 30
            self.window?.contentView?.layoutSubtreeIfNeeded()
            if atBottom { self.detail.scrollToEndOfDocument(nil) }
        }
        questionField.isBordered = false
        questionField.drawsBackground = false
        questionField.focusRingType = .none
        questionField.target = self
        questionField.action = #selector(submitQuestion)
        questionField.delegate = self
        questionField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        sendButton.bezelStyle = .rounded
        sendButton.isBordered = false
        sendButton.refusesFirstResponder = true
        sendButton.target = self
        sendButton.action = #selector(sendOrStop)
        errorLabel.font = .systemFont(ofSize: 11)
        errorLabel.textColor = .systemOrange
        errorLabel.lineBreakMode = .byTruncatingTail
        errorLabel.isHidden = true

        compactIconButton.isBordered = false
        compactIconButton.image = NSImage(systemSymbolName: "arrow.down.right.and.arrow.up.left", accessibilityDescription: L("压缩上下文"))?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
        compactIconButton.contentTintColor = .secondaryLabelColor
        compactIconButton.toolTip = L("压缩上下文：把较早的问答写成摘要，之后只发摘要和最近的消息（也可以输入 /compact 重点）")
        compactIconButton.refusesFirstResponder = true
        compactIconButton.target = self
        compactIconButton.action = #selector(compactClicked)
        let cardBottom = NSStackView(views: [modelBar, compactIconButton, sendButton])
        cardBottom.spacing = 8
        cardBottom.alignment = .centerY
        let cardStack = NSStackView(views: [questionField, cardBottom])
        cardStack.orientation = .vertical
        cardStack.alignment = .leading
        cardStack.spacing = 6
        cardStack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 6, right: 8)
        let card = ComposerCard()
        card.addSubview(cardStack)
        cardStack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            cardStack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            cardStack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            cardStack.topAnchor.constraint(equalTo: card.topAnchor),
            cardStack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            questionField.widthAnchor.constraint(equalTo: cardStack.widthAnchor, constant: -20),
            cardBottom.widthAnchor.constraint(equalTo: cardStack.widthAnchor, constant: -20),
        ])

        hintLabel.font = .systemFont(ofSize: 11)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        hintButton.title = L("压缩上下文")
        hintButton.bezelStyle = .inline
        hintButton.controlSize = .small
        hintButton.font = .systemFont(ofSize: 11)
        hintButton.refusesFirstResponder = true
        hintButton.target = self
        hintButton.action = #selector(compactClicked)
        hintBar = NSStackView(views: [hintLabel, hintButton])
        hintBar.spacing = 6
        hintBar.isHidden = true
        slashMenu.onPick = { [weak self] cmd in
            guard let self else { return }
            self.questionField.stringValue = cmd.name + " "
            // 光标放到末尾，接着可以输入重点
            self.questionField.currentEditor()?.selectedRange = NSRange(location: (self.questionField.stringValue as NSString).length, length: 0)
        }
        inputBar = NSStackView(views: [hintBar, errorLabel, slashMenu, card])
        inputBar.orientation = .vertical
        inputBar.alignment = .leading
        inputBar.spacing = 8
        inputBar.edgeInsets = NSEdgeInsets(top: 10, left: 16, bottom: 14, right: 16)
        card.widthAnchor.constraint(equalTo: inputBar.widthAnchor, constant: -32).isActive = true
        slashMenu.widthAnchor.constraint(equalTo: card.widthAnchor).isActive = true

        let topLine = NSBox()
        topLine.boxType = .separator
        let bottomLine = NSBox()
        bottomLine.boxType = .separator
        inputSeparator = bottomLine

        let right = NSStackView(views: [header, topLine, detailScroll, emptyLabel, bottomLine, inputBar])
        right.orientation = .vertical
        right.alignment = .leading
        right.spacing = 0
        // 竖排的 NSStackView 默认不拉伸子视图：每一块都铺满宽度
        for v in right.arrangedSubviews { v.widthAnchor.constraint(equalTo: right.widthAnchor).isActive = true }
        emptyLabel.setContentHuggingPriority(.defaultLow, for: .vertical)

        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(left)
        split.addArrangedSubview(right)
        split.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(split)
        right.addSubview(jumpBar)  // 浮在详情右下角，不参与排版
        NSLayoutConstraint.activate([
            jumpBar.trailingAnchor.constraint(equalTo: detailScroll.trailingAnchor, constant: -22),
            jumpBar.bottomAnchor.constraint(equalTo: detailScroll.bottomAnchor, constant: -14),
        ])
        NSLayoutConstraint.activate([
            split.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            split.topAnchor.constraint(equalTo: content.topAnchor),
            split.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            left.widthAnchor.constraint(greaterThanOrEqualToConstant: 220),
            left.widthAnchor.constraint(lessThanOrEqualToConstant: 380),
            right.widthAnchor.constraint(greaterThanOrEqualToConstant: 360),
        ])
        // 拉大窗口时列表宽度不变，多出来的给右边
        split.setHoldingPriority(NSLayoutConstraint.Priority(260), forSubviewAt: 0)
        split.setHoldingPriority(NSLayoutConstraint.Priority(250), forSubviewAt: 1)
        left.isHidden = UserDefaults.standard.bool(forKey: "chatHistory.sidebarHidden")
        updateFontControls()

        // ⌘− / ⌘+（⌘=）/ ⌘0 调字号；只在本窗口是 key 时生效
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command, .control],
               event.charactersIgnoringModifiers?.lowercased() == "s" {
                let windowNumber = event.windowNumber
                let handled = MainActor.assumeIsolated { () -> Bool in
                    guard let self, windowNumber == self.window?.windowNumber else { return false }
                    self.toggleSidebar()
                    return true
                }
                return handled ? nil : event
            }
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  let key = event.charactersIgnoringModifiers, ["-", "=", "+", "0"].contains(key) else { return event }
            let windowNumber = event.windowNumber
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, windowNumber == self.window?.windowNumber else { return false }
                switch key {
                case "-": self.fontSmaller()
                case "0": self.fontReset()
                default: self.fontLarger()
                }
                return true
            }
            return handled ? nil : event
        }
    }

    // MARK: - 字号

    @objc private func fontSmaller() { setFontSize(fontSize - 1) }
    @objc private func fontLarger() { setFontSize(fontSize + 1) }
    @objc private func fontReset() { setFontSize(Self.defaultFontSize) }

    private func setFontSize(_ size: Double) {
        let clamped = min(max(size, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
        guard clamped != fontSize else { NSSound.beep(); return }
        fontSize = clamped
        SettingsStore.shared.chatHistoryFontSize = clamped
        updateFontControls()
        // 保持阅读位置：按比例滚回去
        let clip = detail.enclosingScrollView?.contentView
        let ratio = (clip.map { $0.bounds.minY / max(detail.frame.height, 1) }) ?? 0
        if let session = selected {
            detail.textStorage?.setAttributedString(renderShown(session))
            if let container = detail.textContainer { detail.layoutManager?.ensureLayout(for: container) }
            if clip != nil { detail.scroll(NSPoint(x: 0, y: ratio * detail.frame.height)) }
        }
    }

    private func updateFontControls() {
        sizeLabel.stringValue = "\(Int(fontSize))"
        smallerButton.isEnabled = fontSize > Self.fontSizeRange.lowerBound
        largerButton.isEnabled = fontSize < Self.fontSizeRange.upperBound
    }

    // MARK: - 数据

    private func reload(keepSelection: Bool) {
        let selectedID = keepSelection && table.selectedRow >= 0 && table.selectedRow < rows.count ? rows[table.selectedRow].id : nil
        rows = ChatHistory.shared.store.search(searchField.stringValue)
        table.reloadData()
        if let selectedID, let index = rows.firstIndex(where: { $0.id == selectedID }) {
            table.selectRowIndexes([index], byExtendingSelection: false)
        } else if !rows.isEmpty {
            table.selectRowIndexes([0], byExtendingSelection: false)
        }
        showDetail()
    }

    @objc private func searchChanged() { reload(keepSelection: false) }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let s = rows[row]
        let title = NSTextField(labelWithString: (s.isPinned ? "📌 " : "") + s.title)
        title.font = .systemFont(ofSize: 13, weight: .medium)
        title.lineBreakMode = .byTruncatingTail
        let selection = NSTextField(labelWithString: s.selection.replacingOccurrences(of: "\n", with: " "))
        selection.font = .systemFont(ofSize: 11)
        selection.textColor = .secondaryLabelColor
        selection.lineBreakMode = .byTruncatingTail
        let meta = NSTextField(labelWithString: Self.dateFormatter.string(from: s.updatedAt) + " · " + L("%@ 问", "\(s.questionCount)"))
        meta.font = .systemFont(ofSize: 10)
        meta.textColor = .tertiaryLabelColor
        for label in [title, selection, meta] {
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let stack = NSStackView(views: [title, selection, meta])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stack.setHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)  // 文字栏占满，⋯ 靠右

        // ⋯：置顶、重命名、复制、压缩、删除。鼠标移到这一行才出现，移到 ⋯ 上显示成按钮
        let more = HoverIconButton(symbol: "ellipsis", label: L("更多操作"))
        more.tag = row
        more.target = self
        more.action = #selector(showRowMenu(_:))
        more.alphaValue = 0

        let cell = SessionCellView(content: stack, more: more)
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        SessionRowView()
    }

    // MARK: - 会话的更多操作

    /// 右键菜单：和 ⋯ 一样的操作，作用于右键点到的那一行。
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = table.clickedRow
        guard rows.indices.contains(row) else { return }
        for item in rowMenu(for: rows[row]).items {
            item.menu?.removeItem(item)
            menu.addItem(item)
        }
        menu.autoenablesItems = false
    }

    @objc private func showRowMenu(_ sender: NSButton) {
        guard rows.indices.contains(sender.tag) else { return }
        table.selectRowIndexes([sender.tag], byExtendingSelection: false)
        let menu = rowMenu(for: rows[sender.tag])
        let button = sender as? HoverIconButton
        button?.isMenuOpen = true
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
        // 菜单关掉后：鼠标已经离开这一行就收起 ⋯
        button?.isMenuOpen = false
        (sequence(first: sender as NSView, next: { $0.superview }).first { $0 is SessionRowView } as? SessionRowView)?.refreshHover()
    }

    private func rowMenu(for session: ChatSession) -> NSMenu {
        let menu = NSMenu()
        func item(_ title: String, _ symbol: String, _ action: Selector) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = self
            i.representedObject = session.id
            i.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            menu.addItem(i)
            return i
        }
        _ = item(session.isPinned ? L("取消置顶") : L("置顶"), session.isPinned ? "pin.slash" : "pin", #selector(menuTogglePin(_:)))
        _ = item(L("重命名…"), "pencil", #selector(menuRename(_:)))
        _ = item(L("复制整段会话"), "doc.on.doc", #selector(menuCopy(_:)))
        let compact = item(L("压缩上下文"), "arrow.down.right.and.arrow.up.left", #selector(menuCompact(_:)))
        compact.isEnabled = LLMTranslator.isConfigured && answering == nil && compactingID == nil
            && ChatCompactor.compactableCount(session.messages, session.compaction) >= ChatCompactor.minimumToCompact
        menu.autoenablesItems = false
        menu.addItem(.separator())
        let delete = item(L("删除…"), "trash", #selector(menuDelete(_:)))
        delete.attributedTitle = NSAttributedString(string: L("删除…"), attributes: [.foregroundColor: NSColor.systemRed])
        return menu
    }

    private func session(from item: NSMenuItem) -> ChatSession? {
        guard let id = item.representedObject as? UUID else { return nil }
        return ChatHistory.shared.store.sessions.first { $0.id == id }
    }

    @objc private func menuTogglePin(_ item: NSMenuItem) {
        guard let s = session(from: item) else { return }
        ChatHistory.shared.setPinned(!s.isPinned, id: s.id)
    }

    @objc private func menuRename(_ item: NSMenuItem) {
        guard let s = session(from: item), let window else { return }
        let alert = NSAlert()
        alert.messageText = L("重命名会话")
        alert.addButton(withTitle: L("好"))
        alert.addButton(withTitle: L("取消"))
        let field = NSTextField(string: s.title)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            MainActor.assumeIsolated { ChatHistory.shared.setTopic(String(name.prefix(60)), id: s.id) }
        }
    }

    @objc private func menuCopy(_ item: NSMenuItem) {
        guard let s = session(from: item) else { return }
        copy(s)
    }

    @objc private func menuCompact(_ item: NSMenuItem) {
        guard let s = session(from: item) else { return }
        if selected?.id != s.id, let row = rows.firstIndex(where: { $0.id == s.id }) {
            table.selectRowIndexes([row], byExtendingSelection: false)
        }
        compactSelected(focus: nil)
    }

    @objc private func menuDelete(_ item: NSMenuItem) {
        guard let s = session(from: item) else { return }
        confirmDelete(s)
    }

    /// 删除前确认：彻底删除，无法恢复。
    private func confirmDelete(_ s: ChatSession) {
        guard let window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("删除这条会话？")
        alert.informativeText = L("「%@」将被彻底删除，无法恢复。", s.title)
        let delete = alert.addButton(withTitle: L("删除"))
        delete.hasDestructiveAction = true
        alert.addButton(withTitle: L("取消"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.answering?.session.id == s.id {
                    self.answerTask?.cancel()
                    self.answerTask = nil
                    self.answering = nil
                }
                ChatHistory.shared.delete(id: s.id)
            }
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) { showDetail() }

    private var selected: ChatSession? {
        let row = table.selectedRow
        return row >= 0 && row < rows.count ? rows[row] : nil
    }

    private func showDetail() {
        let session = selected
        deleteButton.isEnabled = session != nil
        copyButton.isEnabled = session != nil
        emptyLabel.isHidden = session != nil
        detail.enclosingScrollView?.isHidden = session == nil
        inputBar.isHidden = session == nil
        inputSeparator?.isHidden = session == nil
        headerTitle.stringValue = session?.title ?? L("追问历史")
        headerMeta.stringValue = session.map {
            Self.dateFormatter.string(from: $0.updatedAt) + " · " + L("%@ 问", "\($0.questionCount)") + " · " + $0.model
        } ?? ""
        updateInput()
        guard let session else {
            jumpBar.isHidden = true
            emptyLabel.stringValue = ChatHistory.shared.store.sessions.isEmpty
                ? (SettingsStore.shared.translateChatHistory ? L("还没有追问记录。在翻译弹窗里提问后会保存在这里。") : L("已关闭保存追问历史（设置 → 翻译）。"))
                : L("没有匹配的会话")
            return
        }
        if shownID != session.id { expandedReasoning = [] }
        let clip = detail.enclosingScrollView?.contentView
        let oldOrigin = clip?.bounds.origin ?? .zero
        detail.textStorage?.setAttributedString(renderShown(session))
        if answering?.session.id == session.id || scrollToEndOnce {
            scrollToEndOnce = false
            detail.scrollToEndOfDocument(nil)
        } else if shownID != session.id {
            detail.scrollToBeginningOfDocument(nil)
        } else if let clip, let container = detail.textContainer {
            detail.layoutManager?.ensureLayout(for: container)
            clip.scroll(to: oldOrigin)
            detail.enclosingScrollView?.reflectScrolledClipView(clip)
        }
        shownID = session.id
        updateJumpButtons()
    }

    /// 选中的会话正在回答时，显示回答中的版本（含部分回答）。
    private func renderShown(_ session: ChatSession) -> NSAttributedString {
        renderedWidth = detail.enclosingScrollView?.contentSize.width ?? 500
        let width = max(260, renderedWidth - detail.textContainerInset.width * 2 - 12)
        guard let answering, answering.session.id == session.id else {
            return Self.render(session, fontSize: fontSize, width: width, expanded: expandedReasoning)
        }
        var live = answering.session
        let r = answering.partial.reasoning
        live.messages.append(ChatMessage(role: .assistant, text: answering.partial.answer, reasoning: r.isEmpty ? nil : r))
        return Self.render(live, fontSize: fontSize, width: width, expanded: expandedReasoning, liveIndex: live.messages.count - 1)
    }

    /// 详情里只有内部链接可点（加载图片、展开思考过程）；其它链接一律不打开。
    /// 点到图表图片（附件）时：按它身上的链接处理（打开大图）。
    func textView(_ textView: NSTextView, clickedOn cell: NSTextAttachmentCellProtocol, in cellFrame: NSRect, at charIndex: Int) {
        guard let storage = textView.textStorage, charIndex < storage.length,
              let link = storage.attribute(.link, at: charIndex, effectiveRange: nil) else { return }
        _ = self.textView(textView, clickedOnLink: link, at: charIndex)
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        switch ChatRenderer.handleClick(link, expanded: &expandedReasoning) {
        case .redraw: showDetail()
        case .compact: compactSelected(focus: nil)
        case .chart(let spec): ChartViewerController.show(spec)
        case .none: break
        }
        return true
    }

    // MARK: - 压缩上下文

    // MARK: - 置顶 / 置底

    @objc private func detailScrolled() { updateJumpButtons() }

    private var renderedWidth: CGFloat = 0

    @objc private func detailResized() {
        guard window?.inLiveResize != true, selected != nil,
              abs((detail.enclosingScrollView?.contentSize.width ?? 0) - renderedWidth) > 1 else { return }
        showDetail()
    }

    func windowDidEndLiveResize(_ notification: Notification) { detailResized() }

    /// 内容超过两屏时才出现；已在顶部就不显示「置顶」，已在底部就不显示「置底」。
    private func updateJumpButtons() {
        guard let clip = detail.enclosingScrollView?.contentView, selected != nil else { jumpBar.isHidden = true; return }
        let visible = clip.bounds.height
        let total = detail.frame.height
        let y = clip.bounds.origin.y
        let long = total > visible * 2
        jumpTopButton.isHidden = !long || y < 60
        jumpBottomButton.isHidden = !long || y > total - visible - 60
        jumpBar.isHidden = jumpTopButton.isHidden && jumpBottomButton.isHidden
    }

    @objc private func jumpToTop() { scrollDetail(toY: 0) }

    @objc private func jumpToBottom() {
        guard let clip = detail.enclosingScrollView?.contentView else { return }
        scrollDetail(toY: max(0, detail.frame.height - clip.bounds.height))
    }

    private func scrollDetail(toY y: CGFloat) {
        guard let scroll = detail.enclosingScrollView else { return }
        let clip = scroll.contentView
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.25
            ctx.allowsImplicitAnimation = true
            clip.animator().setBoundsOrigin(NSPoint(x: clip.bounds.origin.x, y: y))
        } completionHandler: {
            MainActor.assumeIsolated {
                scroll.reflectScrolledClipView(clip)
                self.updateJumpButtons()
            }
        }
    }

    @objc private func compactClicked() { compactSelected(focus: nil) }

    /// 手动压缩选中的会话（按钮、/compact 命令、提示里的链接）。
    private func compactSelected(focus: String?) {
        guard answering == nil, compactingID == nil, let session = selected, LLMTranslator.isConfigured else { return }
        guard ChatCompactor.compactableCount(session.messages, session.compaction) >= ChatCompactor.minimumToCompact else {
            showNotice(L("对话还很短，暂时不需要压缩"))
            return
        }
        compactingID = session.id
        errorLabel.isHidden = true
        updateInput()
        Task { [weak self] in
            do {
                if let c = try await ChatCompactionService.compact(selection: session.selection, history: session.messages,
                                                                   previous: session.compaction, focus: focus) {
                    self?.expandedReasoning.insert(ChatRenderer.compactionKey)  // 刚压完展开摘要给用户看一眼
                    self?.scrollToEndOnce = true
                    ChatHistory.shared.setCompaction(c, id: session.id)
                }
            } catch {
                self?.showNotice(L("压缩失败：%@", error.localizedDescription))
            }
            self?.compactingID = nil
            self?.showDetail()
        }
    }

    private func showNotice(_ text: String) {
        errorLabel.stringValue = text
        errorLabel.isHidden = false
    }

    // MARK: - 继续追问

    /// 输入框状态：没接模型、关了历史、别的会话正在回答时不能问。
    private func updateInput() {
        let isAnsweringHere = answering != nil && answering?.session.id == selected?.id
        let name = isAnsweringHere ? "stop.circle.fill" : "arrow.up.circle.fill"
        sendButton.image = NSImage(systemSymbolName: name, accessibilityDescription: isAnsweringHere ? L("停止") : L("发送"))?
            .withSymbolConfiguration(.init(pointSize: 21, weight: .regular))
        sendButton.contentTintColor = .controlAccentColor
        sendButton.toolTip = isAnsweringHere ? L("停止回答") : L("发送（回车）")

        let reason: String? = !LLMTranslator.isConfigured ? L("在设置 → 翻译里接入大模型后，可以就选中内容继续追问")
            : !SettingsStore.shared.translateChatHistory ? L("已关闭保存追问历史（设置 → 翻译）。")
            : nil
        let busy = answering != nil || compactingID != nil
        questionField.isEnabled = reason == nil && !busy
        questionField.placeholderString = reason ?? L("追问…（回车发送，⇧回车换行，/ 查看命令）")
        sendButton.isEnabled = reason == nil && (answering == nil || isAnsweringHere) && compactingID == nil

        // 压缩：进行中显示状态；对话较长时提示
        let session = selected
        compactIconButton.isEnabled = reason == nil && !busy
            && session.map { ChatCompactor.compactableCount($0.messages, $0.compaction) >= ChatCompactor.minimumToCompact } == true
        if compactingID != nil, compactingID == session?.id {
            hintLabel.stringValue = L("正在压缩上下文…")
            hintButton.isHidden = true
            hintBar.isHidden = false
        } else if reason == nil, !busy, let session,
                  ChatCompactor.level(history: session.messages, compaction: session.compaction) != .fine {
            let tokens = ChatCompactor.conversationTokens(history: session.messages, compaction: session.compaction)
            hintLabel.stringValue = L("对话较长（约 %@ tokens），压缩可以省流量和算力", "\(tokens)")
            hintButton.isHidden = false
            hintBar.isHidden = false
        } else {
            hintBar.isHidden = true
        }
    }

    @objc private func sendOrStop() {
        if answering != nil { stopAnswer() } else { submitQuestion() }
    }

    @objc private func submitQuestion() {
        let text = questionField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, answering == nil, compactingID == nil, var session = selected, LLMTranslator.isConfigured,
              SettingsStore.shared.translateChatHistory else { return }
        if let focus = ChatCompactor.command(in: text) {
            questionField.stringValue = ""
            compactSelected(focus: focus.isEmpty ? nil : focus)
            return
        }
        let settings = SettingsStore.shared
        let baseURL = settings.translateLLMBaseURL
        let model = settings.translateLLMModel
        let answerLanguage = settings.translateTargets.first ?? session.targetLanguage
        let thinking = settings.chatThinking
        questionField.stringValue = ""
        errorLabel.isHidden = true

        // 上次停在"只问了没回答"的状态：去掉那个问题
        if session.messages.last?.role == .user { session.messages.removeLast() }
        session.messages.append(ChatMessage(role: .user, text: String(text.prefix(LLMChat.maxQuestionLength))))
        answering = (session, ChatReply())
        showDetail()

        let asked = session
        answerTask = Task { [weak self] in
            var session = asked
            // 对话超过自动压缩线：先压缩较早的内容再提问（压缩失败就照常提问）
            let earlier = Array(session.messages.dropLast())
            if ChatCompactor.level(history: earlier, compaction: session.compaction) == .auto {
                self?.compactingID = session.id
                self?.updateInput()
                if let c = try? await ChatCompactionService.compact(selection: session.selection, history: earlier,
                                                                    previous: session.compaction, focus: nil),
                   !Task.isCancelled {
                    session.compaction = c
                    self?.answering?.session.compaction = c
                    ChatHistory.shared.setCompaction(c, id: session.id)
                }
                self?.compactingID = nil
                self?.updateInput()
                guard !Task.isCancelled else { return }
            }
            let messages = LLMChat.messages(answerLanguage: answerLanguage, selection: session.selection, context: nil,
                                            translation: session.translation, history: session.messages,
                                            compaction: session.compaction)
            do {
                let reply = try await LLMTranslator.shared.chat(baseURL: baseURL, model: model, messages: messages, thinking: thinking) { [weak self] partial in
                    guard let self, !Task.isCancelled, self.answering?.session.id == session.id else { return }
                    self.answering?.partial = partial
                    if self.selected?.id == session.id {
                        self.detail.textStorage?.setAttributedString(self.renderShown(session))
                        self.detail.scrollToEndOfDocument(nil)
                    }
                }
                guard !Task.isCancelled else { return }
                self?.finishAnswer(session, reply: reply, model: model)
                if reply.thinkingIgnored {
                    self?.errorLabel.stringValue = L("这个模型不支持切换思考模式，已按默认方式回答")
                    self?.errorLabel.isHidden = false
                }
            } catch {
                guard !Task.isCancelled, let self else { return }
                if (error as? URLError)?.code == .cancelled || error is CancellationError { return }
                self.answering = nil
                self.answerTask = nil
                self.errorLabel.stringValue = L("回答失败：%@", error.localizedDescription)
                self.errorLabel.isHidden = false
                self.questionField.stringValue = text
                self.showDetail()
            }
        }
    }

    private func finishAnswer(_ session: ChatSession, reply: ChatReply, model: String) {
        var session = session
        session.messages.append(ChatMessage(role: .assistant, text: reply.answer, reasoning: reply.reasoning.isEmpty ? nil : reply.reasoning))
        session.model = model
        answering = nil
        answerTask = nil
        scrollToEndOnce = true
        ChatHistory.shared.save(session)  // 移到列表最前；reload 会保持选中这条
        showDetail()
        window?.makeFirstResponder(questionField)
    }

    /// 停止：保留已生成的部分。
    private func stopAnswer() {
        guard let current = answering else { return }
        answerTask?.cancel()
        if current.partial.answer.isEmpty && current.partial.reasoning.isEmpty {
            answering = nil
            answerTask = nil
            showDetail()
        } else {
            var reply = current.partial
            reply.answer += " …"
            finishAnswer(current.session, reply: reply, model: SettingsStore.shared.translateLLMModel)
        }
    }

    /// 输入框里按 Esc：清空输入。
    func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSTextField) === questionField else { return }
        slashMenu.update(for: questionField.stringValue)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard (obj.object as? NSTextField) === questionField else { return }
        slashMenu.hide()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if control === questionField, questionField.handleNewline(textView, selector) { return true }
        if control === questionField, slashMenu.handle(selector) { return true }
        guard control === questionField, selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        if answering != nil { stopAnswer(); return true }
        if !questionField.stringValue.isEmpty { questionField.stringValue = ""; return true }
        return false
    }

    /// 会话详情：原文、译文，然后是问答。
    /// fontSize 是正文字号；标题、问题略大一号，说明文字小 3 号（不小于 10）。
    /// width 是图表和图片的最大宽度；expanded 是点开了思考过程的消息序号；liveIndex 是正在生成的那条。
    static func render(_ s: ChatSession, fontSize: Double = defaultFontSize, width: CGFloat = 480,
                       expanded: Set<Int> = [], liveIndex: Int? = nil) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let size = CGFloat(fontSize)
        let body = NSFont.systemFont(ofSize: size)
        let small = NSFont.systemFont(ofSize: max(10, size - 3))
        let gap = NSFont.systemFont(ofSize: max(6, size * 0.6))
        // 记下需要加底色的段落（原文卡片、每个问题），最后统一设段落样式
        // bubble：靠右的气泡（左边留白、正文宽度，单位点），nil 表示占满整行
        var blocks: [(NSRange, NSColor, (leftMargin: CGFloat, contentWidth: CGFloat)?)] = []
        func add(_ text: String, _ attrs: [NSAttributedString.Key: Any]) { out.append(NSAttributedString(string: text, attributes: attrs)) }
        func block(_ color: NSColor, bubble: (leftMargin: CGFloat, contentWidth: CGFloat)? = nil, _ build: () -> Void) {
            let start = out.length
            build()
            blocks.append((NSRange(location: start, length: out.length - start), color, bubble))
        }

        // 原文卡片：语言方向 + 原文 + 译文
        block(NSColor.secondaryLabelColor.withAlphaComponent(0.07)) {
            add(L("原文") + " · \(TranslateLanguage.shortName(s.sourceLanguage)) → \(TranslateLanguage.shortName(s.targetLanguage))\n",
                [.font: small, .foregroundColor: NSColor.tertiaryLabelColor])
            add(s.selection, [.font: NSFont.systemFont(ofSize: size + 1, weight: .medium), .foregroundColor: NSColor.labelColor])
            if let t = s.translation, !t.isEmpty {
                add("\n" + t, [.font: body, .foregroundColor: NSColor.secondaryLabelColor])
            }
            add("\n", [.font: body])
        }

        for (i, m) in s.messages.enumerated() {
            add("\n", [.font: gap])
            if let c = s.compaction, c.coveredCount == i, i > 0 {
                out.append(ChatRenderer.compactionDivider(c, expanded: expanded.contains(ChatRenderer.compactionKey), font: body))
                add("\n", [.font: body])
                add("\n", [.font: gap])
            }
            switch m.role {
            case .user:
                // 用户的问题：靠右的气泡，宽度跟着文字走，最宽 80%
                let questionFont = NSFont.systemFont(ofSize: size, weight: .medium)
                let maxBubble = width * 0.8
                let textWidth = (m.text as NSString).boundingRect(
                    with: NSSize(width: maxBubble - 28, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin], attributes: [.font: questionFont]).width
                let bubble = min(maxBubble, ceil(textWidth) + 28 + 6)
                block(NSColor.controlAccentColor.withAlphaComponent(0.10),
                      bubble: (leftMargin: max(0, width - bubble), contentWidth: bubble - 28)) {
                    add(m.text + "\n", [.font: questionFont, .foregroundColor: NSColor.labelColor])
                }
            case .assistant:
                if let r = m.reasoning, !r.isEmpty {
                    // 正在思考、还没开始回答时展开，开始回答后收起（用户点开的保持展开）
                    let liveThinking = i == liveIndex && m.text.isEmpty
                    out.append(ChatRenderer.reasoning(r, expanded: expanded.contains(i) || liveThinking, live: liveThinking, key: i, font: body))
                    add("\n", [.font: body])
                }
                if m.text.isEmpty, i == liveIndex, m.reasoning?.isEmpty != false {
                    add("…", [.font: body, .foregroundColor: NSColor.secondaryLabelColor])
                }
                out.append(ChatRenderer.render(m.text.trimmingCharacters(in: .whitespacesAndNewlines), font: body, width: width))
                add("\n", [.font: body])
            }
        }

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = (size * 0.25).rounded()
        paragraph.paragraphSpacing = (size * 0.2).rounded()
        RoundedTextBlock.applyLineSpacing(paragraph, to: out)
        for (range, color, bubble) in blocks {
            out.addAttribute(.paragraphStyle, value: RoundedTextBlock.paragraph(color: color, padding: 10, base: paragraph,
                                                                                bubble: bubble), range: range)
        }
        return out
    }

    // MARK: - 操作

    @objc private func deleteSession() {
        guard let s = selected else { return }
        confirmDelete(s)
    }

    @objc private func copySession() {
        guard let s = selected else { return }
        copy(s)
    }

    private func copy(_ s: ChatSession) {
        var lines = [s.selection]
        if let t = s.translation, !t.isEmpty { lines.append(t) }
        for m in s.messages { lines.append(m.role == .user ? "Q: \(m.text)" : m.text) }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n\n"), forType: .string)
    }

    override func keyDown(with event: NSEvent) {
        // Delete 键删除选中会话（搜索框里打字时不会走到这里）
        if event.keyCode == 51 || event.keyCode == 117 { deleteSession() } else { super.keyDown(with: event) }
    }
}

/// 输入卡片：圆角、细边框、略浅的底色；深浅色自动跟随。
final class ComposerCard: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 1
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
        layer?.borderColor = NSColor.separatorColor.cgColor
    }

    override var wantsUpdateLayer: Bool { true }
}

/// 侧栏底色：很淡的米白（只带一点暖色），比右边详情稍深；深色模式下是略亮的灰。
final class SidebarBackground: NSView {
    static let color = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.168, green: 0.166, blue: 0.163, alpha: 1)
            : NSColor(srgbRed: 0.963, green: 0.96, blue: 0.952, alpha: 1)
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = Self.color.cgColor }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// 浮在内容上的圆形小按钮（置顶 / 置底）。
final class FloatingIconButton: NSButton {
    init(symbol: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: 30, height: 30))
        isBordered = false
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
        contentTintColor = .secondaryLabelColor
        refusesFirstResponder = true
        wantsLayer = true
        layer?.cornerRadius = 15
        layer?.borderWidth = 1
        shadow = NSShadow()
        layer?.shadowOpacity = 0.12
        layer?.shadowRadius = 3
        layer?.shadowOffset = NSSize(width: 0, height: -1)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 30).isActive = true
        heightAnchor.constraint(equalToConstant: 30).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
        layer?.borderColor = NSColor.separatorColor.cgColor
    }
}

/// 会话列表的一行：选中是浅灰圆角底（不管列表有没有焦点，都不变蓝），鼠标经过时淡一点的灰；
/// 经过时右边才出现 ⋯。
final class SessionRowView: NSTableRowView {
    private var hovering = false { didSet { if hovering != oldValue { needsDisplay = true; updateMore() } } }
    private var tracking: NSTrackingArea?

    static let selectedColor = NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.11) : NSColor(white: 0, alpha: 0.075)
    }
    static let hoverColor = NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.06) : NSColor(white: 0, alpha: 0.04)
    }

    override var isEmphasized: Bool { get { false } set {} }
    override var isSelected: Bool { didSet { updateMore() } }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    /// 按鼠标现在的位置重新判断是否悬停（弹出菜单期间收不到进出事件）。
    func refreshHover() {
        guard let window else { return }
        let p = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        hovering = bounds.contains(p)
        updateMore()
    }

    override func prepareForReuse() { super.prepareForReuse(); hovering = false }

    private var card: NSRect { bounds.insetBy(dx: 2, dy: 1) }

    override func drawSelection(in dirtyRect: NSRect) {
        Self.selectedColor.setFill()
        NSBezierPath(roundedRect: card, xRadius: 8, yRadius: 8).fill()
    }

    override func drawBackground(in dirtyRect: NSRect) {
        guard hovering, !isSelected else { return }
        Self.hoverColor.setFill()
        NSBezierPath(roundedRect: card, xRadius: 8, yRadius: 8).fill()
    }

    private func updateMore() {
        guard let cell = subviews.compactMap({ $0 as? SessionCellView }).first else { return }
        cell.setMoreVisible(hovering || cell.more.isMenuOpen)
    }
}

/// 一行的内容：左边标题 / 原文 / 时间，右边 ⋯。
final class SessionCellView: NSTableCellView {
    let more: HoverIconButton

    init(content: NSView, more: HoverIconButton) {
        self.more = more
        super.init(frame: .zero)
        content.translatesAutoresizingMaskIntoConstraints = false
        more.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        addSubview(more)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
            content.trailingAnchor.constraint(lessThanOrEqualTo: more.leadingAnchor, constant: -4),
            more.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            more.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func setMoreVisible(_ visible: Bool) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            more.animator().alphaValue = visible ? 1 : 0
        }
    }
}

/// 小图标按钮：平时只是图标，鼠标移上去显示成圆角按钮（浅灰底）。看不见（透明）时不接收点击。
final class HoverIconButton: NSButton {
    private var hovering = false { didSet { needsDisplay = true } }
    var isMenuOpen = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(symbol: String, label: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: 30, height: 26))
        isBordered = false
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .semibold))
        contentTintColor = .secondaryLabelColor
        toolTip = label
        refusesFirstResponder = true
        widthAnchor.constraint(equalToConstant: 30).isActive = true
        heightAnchor.constraint(equalToConstant: 26).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        alphaValue < 0.05 ? nil : super.hitTest(point)
    }

    override func draw(_ dirtyRect: NSRect) {
        if hovering || isMenuOpen {
            SessionRowView.selectedColor.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
        }
        super.draw(dirtyRect)
    }
}
