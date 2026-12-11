import AppKit
import SoketCore

/// 弹窗要显示的内容。先显示原文、音标和词典（本机、即时），译文到了再补上。
struct TranslatePopupState {
    var source: String
    var sourceLanguage: String
    var targetLanguage: String
    var kind: TextKind
    /// 中文拼音 / 日文假名
    var reading: String?
    var dictionary: DictionaryEntry?
    var translation: String?
    var error: String?
    var englishAccent: String
    /// 可切换的取词范围（只有一种时不显示切换控件）和当前范围。
    var scopes: [LookupScope] = []
    var scope: LookupScope = .word
    /// 本次用的翻译引擎；模型名只在大模型时有。
    var engine: TranslateEngine = .apple
    var model: String?
    /// 术语解释（大模型给出）。
    var note: String?
    /// 大模型还在逐字输出。
    var isStreaming = false
    /// 是否可以按 E 换另一个引擎（设置好大模型才行）。
    var canSwitchEngine = false
    /// 系统翻译失败、自动改用大模型时的说明。
    var engineNotice: String?
    /// 设置里的"翻译成"语言（多于一种时弹窗里可切换）。
    var targets: [String] = []
    /// 配置了大模型：可以追问。
    var canAsk = false
    /// 追问对话。
    var chat: [ChatMessage] = []
    var isAnswering = false
    var chatError: String?
    /// 推荐的追问。
    var suggestions: [String] = []
    /// 上下文压缩（较早的问答由摘要代替）。
    var compaction: ChatCompaction?
    /// 追问区的状态文字（比如"正在压缩上下文…"），代替"思考中…"。
    var chatStatus: String?

    var isTranslating: Bool { translation == nil && error == nil }
}

/// 翻译弹窗：不激活本 App 的浮动面板，文字可以选中复制。
@MainActor
final class TranslatePopupController: NSObject {
    static let width: CGFloat = 440
    /// 追问记录区域的最大高度，超出后滚动。
    static let chatMaxHeight: CGFloat = 340
    /// 追问区（问题、回答、输入框）的字号。
    static let chatFontSize: CGFloat = 15
    private static let inset: CGFloat = 16
    private static let contentWidth = width - inset * 2

    // 复用剪贴板面板的 NSPanel 子类：能成为 key window 接收 Esc/⌘C，但不把前台 App 切走
    let panel = ClipboardPickerPanel(
        contentRect: NSRect(x: 0, y: 0, width: width, height: 200),
        styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered, defer: false
    )
    private let effect = NSVisualEffectView()
    private let stack = NSStackView()
    private let translator: AppleTranslator
    private var state: TranslatePopupState?
    private var outsideClickMonitor: Any?
    private(set) var isPinned = false
    /// 关闭时回调（隐藏单词高亮等）。
    var onClose: (() -> Void)?
    /// 用户切换了取词范围（点击切换控件或按 Tab）。
    var onScopeChange: ((LookupScope) -> Void)?
    /// 用户要求换另一个引擎重新翻译（按 E 或点底栏按钮）。
    var onSwitchEngine: (() -> Void)?
    /// 换一种译文语言。
    var onTargetChange: ((String) -> Void)?
    /// 追问（输入框回车或点推荐问题）。
    var onAsk: ((String) -> Void)?
    /// 停止正在生成的回答。
    var onStopAnswer: (() -> Void)?
    var onCompact: (() -> Void)?
    /// 打开追问历史窗口。
    var onOpenHistory: (() -> Void)?

    // 追问区的控件只创建一次：流式刷新、重排时不会丢掉正在输入的文字和光标
    private let questionField = ChatInputField()
    /// 输入 / 时在追问框上方列出命令（比如 /compact）。
    private lazy var slashMenu: SlashCommandMenu = {
        let menu = SlashCommandMenu()
        menu.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
        menu.onPick = { [weak self] cmd in
            guard let self else { return }
            self.questionField.stringValue = cmd.name + " "
            self.questionField.currentEditor()?.selectedRange = NSRange(location: (self.questionField.stringValue as NSString).length, length: 0)
            self.resizeKeepingTop()
        }
        return menu
    }()
    private weak var pinButton: NSButton?
    private let sendButton = NSButton()
    private let historyButton = NSButton()
    private let chatScroll = NSScrollView()
    private let chatTextView = NSTextView()
    private var chatHeight: NSLayoutConstraint!
    private let modelBar = ChatModelBar()
    /// 用户点开了思考过程的消息（按消息序号）。
    private var expandedReasoning: Set<Int> = []
    private var imageObserver: NSObjectProtocol?
    /// 流式更新时直接改这两个标签的文字，不重建整个弹窗（保留选区和滚动位置）。
    private weak var translationLabel: NSTextField?
    private weak var noteLabel: NSTextField?

    /// 弹窗摆放的参照：鼠标位置，或被取词单词的矩形（AppKit 坐标）。
    enum Anchor {
        case cursor(NSPoint)
        case word(CGRect)
    }

    var isVisible: Bool { panel.isVisible }
    var frame: CGRect { panel.frame }
    /// 弹窗被放在单词上方时的底边 y：之后内容变高也保持底边不动。
    private var anchoredAboveY: CGFloat?
    var currentSource: String? { isVisible ? state?.source : nil }
    var currentTranslation: String? { state?.translation }
    var currentSourceLanguage: String? { state?.sourceLanguage }
    var currentChat: [ChatMessage] { state?.chat ?? [] }

    init(translator: AppleTranslator) {
        self.translator = translator
        super.init()
        configurePanel()
        configureChatViews()
        imageObserver = NotificationCenter.default.addObserver(forName: ChatImageLoader.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshChatInPlace() }
        }
    }

    /// 图片加载完、展开思考过程后原地重绘追问区。
    private func refreshChatInPlace() {
        guard isVisible, let state, !state.chat.isEmpty else { return }
        refreshChatText(state)
        resizeKeepingTop()
    }

    private func configurePanel() {
        panel.level = .popUpMenu
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.animationBehavior = .utilityWindow
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.keyHandler = { [weak self] event in
            MainActor.assumeIsolated { self?.handleKey(event) ?? false }
        }

        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.masksToBounds = true
        panel.contentView = effect

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 14, left: Self.inset, bottom: 12, right: Self.inset)
        stack.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            stack.topAnchor.constraint(equalTo: effect.topAnchor),
            stack.widthAnchor.constraint(equalToConstant: Self.width),
        ])

        // 系统翻译需要一个在窗口里的 SwiftUI 宿主视图（下载语言包的提示会挂在这个窗口上）
        effect.addSubview(translator.hostView)
    }

    // MARK: - 显示 / 关闭

    /// - Parameter takeFocus: 双击触发时接管键盘（Esc、⌘C、空格可用）；悬停取词时不抢键盘，避免打断正在输入的 App。
    func show(_ state: TranslatePopupState, anchor: Anchor, takeFocus: Bool) {
        if state.chat.isEmpty { expandedReasoning = [] }
        self.state = state
        rebuild()
        let size = NSSize(width: Self.width, height: stack.fittingSize.height)
        let point: NSPoint
        switch anchor {
        case .cursor(let p): point = p
        case .word(let r): point = NSPoint(x: r.midX, y: r.midY)
        }
        let screen = NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let frame: CGRect
        switch anchor {
        case .cursor(let p): frame = PanelPlacement.frameNearCursor(size: size, cursor: p, visibleFrame: visible, offset: 14)
        case .word(let r): frame = PanelPlacement.frameBelow(r, size: size, visibleFrame: visible)
        }
        if case .word(let r) = anchor, frame.minY >= r.maxY { anchoredAboveY = frame.minY } else { anchoredAboveY = nil }
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        if takeFocus { panel.makeKey() }
        installOutsideClickMonitor()
    }

    func update(_ state: TranslatePopupState) {
        guard isVisible else { return }
        let old = self.state
        var state = state
        // 翻译刷新（流式、换引擎）不能冲掉进行中的追问
        if let old, old.source == state.source, !old.chat.isEmpty || old.isAnswering {
            state.chat = old.chat
            state.isAnswering = old.isAnswering
            state.chatError = old.chatError
        }
        self.state = state
        // 流式输出：只有译文/注释的文字变了，就原地改标签
        if let old, old.isStreaming, old.source == state.source, old.scope == state.scope, old.engine == state.engine,
           old.error == nil, state.error == nil, old.translation != nil, let text = state.translation,
           (old.note == nil) == (state.note == nil), old.isStreaming == state.isStreaming,
           let label = translationLabel {
            label.stringValue = text
            if let note = state.note { noteLabel?.stringValue = note }
            resizeKeepingTop()
            return
        }
        rebuild()
        resizeKeepingTop()
    }

    func close() {
        guard panel.isVisible else { return }
        translator.cancelPending()
        questionField.stringValue = ""
        SpeechPlayer.shared.stop()
        removeOutsideClickMonitor()
        isPinned = false
        panel.orderOut(nil)
        onClose?()
    }

    private func resizeKeepingTop() {
        let old = panel.frame
        let height = stack.fittingSize.height
        var frame = NSRect(x: old.minX, y: old.maxY - height, width: Self.width, height: height)
        // 摆在单词上方时，保持底边不动（不然会盖住单词）
        if let anchorTop = anchoredAboveY { frame.origin.y = anchorTop }
        if let vf = panel.screen?.visibleFrame, frame.minY < vf.minY {
            frame.origin.y = vf.minY
        }
        panel.setFrame(frame, display: true, animate: false)
    }

    private func installOutsideClickMonitor() {
        removeOutsideClickMonitor()
        // 全局监听只会收到其他 App 的点击，点弹窗自己不会触发
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isPinned else { return }
                self.close()
            }
        }
    }

    private func removeOutsideClickMonitor() {
        if let m = outsideClickMonitor { NSEvent.removeMonitor(m) }
        outsideClickMonitor = nil
    }

    // MARK: - 键盘

    private func handleKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // 正在追问框里打字：除了 Esc，按键都交给输入框（空格、E、Tab 不能被当成快捷键）
        // ⌘, 打开设置（先关掉弹窗，免得盖住设置窗口）
        if flags == .command, event.charactersIgnoringModifiers == "," {
            close()
            AppDelegate.showSettings()
            return true
        }
        if isEditingQuestion {
            guard UInt32(event.keyCode) == KeyCodes.escape else { return false }
            if slashMenu.isShowing { slashMenu.hide(); resizeKeepingTop(); return true }
            if !questionField.stringValue.isEmpty { questionField.stringValue = ""; return true }
            close()
            return true
        }
        switch (UInt32(event.keyCode), flags) {
        case (KeyCodes.escape, []):
            close()
            return true
        case (KeyCodes.c, .command):
            // 有选中文字时交给文本框自己复制
            if let tv = panel.firstResponder as? NSTextView, tv.selectedRange().length > 0 { return false }
            copyTranslation()
            return true
        case (0x31, []):  // 空格：朗读原文
            speakSource(accent: nil)
            return true
        case (0x31, .shift):  // ⇧空格：朗读译文
            speakTranslation()
            return true
        case (18, .command), (19, .command), (20, .command):  // ⌘1/⌘2/⌘3：切换译文语言
            let index = [18: 0, 19: 1, 20: 2][Int(event.keyCode)] ?? 0
            guard let state, state.targets.indices.contains(index) else { return false }
            if state.targets[index] != state.targetLanguage { onTargetChange?(state.targets[index]) }
            return true
        case (14, []):  // E：换另一个引擎重新翻译
            guard let state, state.canSwitchEngine, !state.isStreaming else { return false }
            onSwitchEngine?()
            return true
        case (KeyCodes.tab, []):  // Tab：扩大范围 词 → 句 → 行 → 词
            guard let state, state.scopes.count > 1 else { return false }
            onScopeChange?(state.scope.next(among: state.scopes))
            return true
        default:
            return false
        }
    }

    // MARK: - 动作

    @objc private func copyTranslation() {
        guard let text = state?.translation, !text.isEmpty else { NSSound.beep(); return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        HUDToast.shared.show(L("已复制译文"), duration: 1.2)
    }

    @objc private func togglePin(_ sender: NSButton) {
        isPinned.toggle()
        sender.image = symbol(isPinned ? "pin.fill" : "pin", label: L("固定"))
        sender.contentTintColor = isPinned ? .controlAccentColor : .secondaryLabelColor
    }

    @objc private func switchEngine() {
        guard let state, state.canSwitchEngine else { NSSound.beep(); return }
        onSwitchEngine?()
    }

    @objc private func scopeChanged(_ sender: NSSegmentedControl) {
        guard let state, state.scopes.indices.contains(sender.selectedSegment) else { return }
        let scope = state.scopes[sender.selectedSegment]
        if scope != state.scope { onScopeChange?(scope) }
    }

    @objc private func speakUS() { speakSource(accent: "en-US") }
    @objc private func speakUK() { speakSource(accent: "en-GB") }
    @objc private func speakSourceDefault() { speakSource(accent: nil) }

    private func speakSource(accent: String?) {
        guard let state else { return }
        let lang = TranslateLanguage.base(state.sourceLanguage) == "en" ? (accent ?? state.englishAccent) : state.sourceLanguage
        SpeechPlayer.shared.speak(state.source, language: lang, slow: state.kind == .word)
    }

    @objc private func speakTranslation() {
        guard let state, let text = state.translation else { return }
        let lang = TranslateLanguage.base(state.targetLanguage) == "en" ? state.englishAccent : state.targetLanguage
        SpeechPlayer.shared.speak(text, language: lang)
    }

    // MARK: - 界面

    private func rebuild() {
        let keepEditing = isEditingQuestion
        defer { if keepEditing { panel.makeFirstResponder(questionField) } }
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let state else { return }

        if state.scopes.count > 1 { stack.addArrangedSubview(scopeRow(state)) }
        stack.addArrangedSubview(headerRow(state))
        if let row = pronunciationRow(state) { stack.addArrangedSubview(row) }
        addSeparator()
        if state.targets.count > 1 { stack.addArrangedSubview(targetRow(state)) }
        stack.addArrangedSubview(translationView(state))
        if let note = state.note, !note.isEmpty {
            let label = selectableLabel(note)
            label.font = .systemFont(ofSize: 12)
            label.textColor = .secondaryLabelColor
            label.preferredMaxLayoutWidth = Self.contentWidth
            noteLabel = label
            stack.addArrangedSubview(label)
        }

        // 开始追问后不再显示词典，把空间留给对话
        if let entry = state.dictionary, !entry.body.isEmpty, state.chat.isEmpty {
            addSeparator()
            let title = caption(L("词典") + " · \(entry.headword)")
            stack.addArrangedSubview(title)
            stack.addArrangedSubview(dictionaryView(entry.body))
        }

        addSeparator()
        for view in chatSection(state) { stack.addArrangedSubview(view) }

        stack.setCustomSpacing(10, after: stack.arrangedSubviews.last!)
        stack.addArrangedSubview(footerRow(state))
    }

    // MARK: - 译文语言

    private func targetRow(_ state: TranslatePopupState) -> NSView {
        let label = caption(L("译成"))
        let control = NSSegmentedControl(labels: state.targets.map { TranslateLanguage.shortName($0) }, trackingMode: .selectOne,
                                         target: self, action: #selector(targetChanged(_:)))
        control.segmentStyle = .rounded
        control.controlSize = .small
        control.refusesFirstResponder = true
        control.selectedSegment = state.targets.firstIndex(of: state.targetLanguage) ?? -1
        control.toolTip = L("换一种译文语言（⌘1/⌘2/⌘3）")
        let row = NSStackView(views: [label, control])
        row.spacing = 8
        row.alignment = .centerY
        return row
    }

    @objc private func targetChanged(_ sender: NSSegmentedControl) {
        guard let state, state.targets.indices.contains(sender.selectedSegment) else { return }
        let code = state.targets[sender.selectedSegment]
        if code != state.targetLanguage { onTargetChange?(code) }
    }

    // MARK: - 追问

    private var isEditingQuestion: Bool {
        guard let editor = panel.firstResponder as? NSTextView, editor.isFieldEditor else { return false }
        return editor.delegate as? NSTextField === questionField
    }

    private func configureChatViews() {
        questionField.placeholderString = L("追问…（回车发送，⇧回车换行，/ 查看命令）")
        questionField.font = .systemFont(ofSize: Self.chatFontSize)
        questionField.maxLines = 5
        // 输入框长高 / 变矮：弹窗跟着改大小（顶边不动）
        questionField.onHeightChange = { [weak self] in
            guard let self, self.isVisible else { return }
            self.resizeKeepingTop()
        }
        questionField.bezelStyle = .roundedBezel
        questionField.focusRingType = .none
        questionField.target = self
        questionField.action = #selector(submitQuestion)
        questionField.delegate = self

        sendButton.bezelStyle = .rounded
        sendButton.isBordered = false
        sendButton.refusesFirstResponder = true
        sendButton.target = self
        sendButton.action = #selector(sendOrStop)

        historyButton.isBordered = false
        historyButton.refusesFirstResponder = true
        historyButton.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: L("追问历史"))?
            .withSymbolConfiguration(.init(pointSize: 16, weight: .regular))
        historyButton.contentTintColor = .secondaryLabelColor
        historyButton.toolTip = L("追问历史")
        historyButton.target = self
        historyButton.action = #selector(openHistory)

        chatTextView.isEditable = false
        chatTextView.isSelectable = true
        chatTextView.drawsBackground = false
        chatTextView.textContainerInset = NSSize(width: 0, height: 2)
        chatTextView.textContainer?.lineFragmentPadding = 0
        chatTextView.isAutomaticLinkDetectionEnabled = false
        chatTextView.delegate = self
        chatTextView.linkTextAttributes = [.foregroundColor: NSColor.controlAccentColor, .cursor: NSCursor.pointingHand]
        chatTextView.isVerticallyResizable = true
        chatTextView.autoresizingMask = [.width]
        chatTextView.textContainer?.widthTracksTextView = true
        chatScroll.documentView = chatTextView
        chatScroll.drawsBackground = false
        chatScroll.hasVerticalScroller = true
        chatScroll.autohidesScrollers = true
        chatScroll.borderType = .noBorder
        chatScroll.translatesAutoresizingMaskIntoConstraints = false
        chatScroll.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
        chatHeight = chatScroll.heightAnchor.constraint(equalToConstant: 40)
        chatHeight.isActive = true
    }

    private func chatSection(_ state: TranslatePopupState) -> [NSView] {
        guard state.canAsk else {
            let hint = caption(L("在设置 → 翻译里接入大模型后，可以就选中内容继续追问"))
            hint.textColor = .tertiaryLabelColor
            return [hint]
        }
        var views: [NSView] = []
        if !state.chat.isEmpty {
            refreshChatText(state)
            views.append(chatScroll)
        }
        if let error = state.chatError {
            let label = NSTextField(wrappingLabelWithString: error)
            label.font = .systemFont(ofSize: Self.chatFontSize - 1)
            label.textColor = .systemOrange
            label.preferredMaxLayoutWidth = Self.contentWidth
            views.append(label)
        }
        if state.chat.isEmpty, !state.suggestions.isEmpty {
            let chips = state.suggestions.map { text -> NSButton in
                let b = NSButton(title: text, target: self, action: #selector(askSuggestion(_:)))
                b.bezelStyle = .rounded
                b.controlSize = .regular
                b.font = .systemFont(ofSize: 13)
                b.refusesFirstResponder = true
                return b
            }
            let row = NSStackView(views: chips)
            row.spacing = 6
            views.append(row)
        }
        updateSendButton(state)
        // 每次重建都重设文字：换了界面语言也能跟上
        questionField.placeholderString = L("追问…（回车发送，⇧回车换行，/ 查看命令）")
        historyButton.toolTip = L("追问历史")
        questionField.isEnabled = true
        views.append(slashMenu)
        let input = NSStackView(views: [historyButton, questionField, sendButton])
        input.spacing = 6
        input.alignment = .bottom  // 多行时按钮贴着最后一行
        questionField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        input.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
        views.append(input)
        modelBar.refresh()
        modelBar.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
        views.append(modelBar)
        return views
    }

    private func updateSendButton(_ state: TranslatePopupState) {
        let name = state.isAnswering ? "stop.circle.fill" : "arrow.up.circle.fill"
        sendButton.image = NSImage(systemSymbolName: name, accessibilityDescription: state.isAnswering ? L("停止") : L("发送"))?
            .withSymbolConfiguration(.init(pointSize: 21, weight: .regular))
        sendButton.contentTintColor = .controlAccentColor
        sendButton.toolTip = state.isAnswering ? L("停止回答") : L("发送（回车）")
    }

    /// 追问记录：问题一行（强调色），回答按简单 Markdown 排版。只是文字：链接不可点，不执行任何内容。
    private func refreshChatText(_ state: TranslatePopupState) {
        let out = NSMutableAttributedString()
        let body = NSFont.systemFont(ofSize: Self.chatFontSize)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        paragraph.paragraphSpacing = 4
        for (i, m) in state.chat.enumerated() {
            if i > 0 { out.append(NSAttributedString(string: "\n\n")) }
            if let c = state.compaction, c.coveredCount == i, i > 0 {
                out.append(ChatRenderer.compactionDivider(c, expanded: expandedReasoning.contains(ChatRenderer.compactionKey), font: body))
                out.append(NSAttributedString(string: "\n\n"))
            }
            switch m.role {
            case .user:
                out.append(NSAttributedString(string: "▸ " + m.text, attributes: [
                    .font: NSFont.systemFont(ofSize: Self.chatFontSize, weight: .semibold), .foregroundColor: NSColor.controlAccentColor]))
            case .assistant:
                let isLive = state.isAnswering && i == state.chat.count - 1
                if let r = m.reasoning, !r.isEmpty {
                    // 回答还没开始时展开显示思考过程，开始回答后自动收起（用户点开的保持展开）
                    let liveThinking = isLive && m.text.isEmpty
                    let expanded = expandedReasoning.contains(i) || liveThinking
                    out.append(ChatRenderer.reasoning(r, expanded: expanded, live: liveThinking, key: i, font: body))
                    if !m.text.isEmpty { out.append(NSAttributedString(string: "\n")) }
                }
                out.append(ChatRenderer.render(m.text, font: body, width: Self.contentWidth - 4))
            }
        }
        if let status = state.chatStatus {
            out.append(NSAttributedString(string: "\n\n" + status, attributes: [.font: body, .foregroundColor: NSColor.secondaryLabelColor]))
        } else if state.isAnswering, state.chat.last?.role == .user {
            out.append(NSAttributedString(string: L("\n\n思考中…"), attributes: [.font: body, .foregroundColor: NSColor.secondaryLabelColor]))
        } else if !state.isAnswering, ChatCompactor.level(history: state.chat, compaction: state.compaction) != .fine {
            // 对话较长：提示可以压缩
            let tokens = ChatCompactor.conversationTokens(history: state.chat, compaction: state.compaction)
            out.append(NSAttributedString(string: "\n\n"))
            out.append(ChatRenderer.compactHint(tokens: tokens, font: body))
        }
        RoundedTextBlock.applyLineSpacing(paragraph, to: out)
        chatTextView.textStorage?.setAttributedString(out)
        chatTextView.frame.size.width = Self.contentWidth
        if let container = chatTextView.textContainer, let lm = chatTextView.layoutManager {
            lm.ensureLayout(for: container)
            let h = ceil(lm.usedRect(for: container).height) + 6
            chatHeight.constant = min(max(h, 22), Self.chatMaxHeight)
        }
        // 正在回答时跟着滚到最后
        if state.isAnswering { chatTextView.scrollToEndOfDocument(nil) }
    }

    /// 只更新追问区（流式回答时调用）：结构没变就原地刷新，不重建弹窗。
    func updateChat(_ chat: [ChatMessage], isAnswering: Bool, error: String?,
                    compaction: ChatCompaction? = nil, status: String? = nil) {
        guard isVisible, var state else { return }
        if chat.isEmpty { expandedReasoning = [] }
        let structureChanged = state.chat.isEmpty != chat.isEmpty || (state.chatError == nil) != (error == nil)
        state.chat = chat
        state.isAnswering = isAnswering
        state.chatError = error
        state.compaction = compaction
        state.chatStatus = status
        self.state = state
        if structureChanged {
            rebuild()
        } else {
            refreshChatText(state)
            updateSendButton(state)
        }
        resizeKeepingTop()
    }

    @objc private func submitQuestion() {
        guard let state, !state.isAnswering else { return }
        let text = questionField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        questionField.stringValue = ""
        ask(text)
    }

    @objc private func askSuggestion(_ sender: NSButton) {
        guard let state, !state.isAnswering else { return }
        ask(sender.title)
    }

    @objc private func openHistory() { onOpenHistory?() }

    @objc private func sendOrStop() {
        if state?.isAnswering == true { onStopAnswer?() } else { submitQuestion() }
    }

    private func ask(_ text: String) {
        // 开始追问后自动固定弹窗：点别处、移开鼠标都不会关掉
        isPinned = true
        pinButton?.image = symbol("pin.fill", label: L("固定"))
        panel.makeKey()
        panel.makeFirstResponder(questionField)
        onAsk?(text)
    }

    /// 底栏：当前引擎（可点击切换）+ 快捷键提示。
    private func footerRow(_ state: TranslatePopupState) -> NSView {
        var engineTitle = state.engine == .apple ? L("系统翻译 · 本机") : L("大模型") + " · \(state.model ?? "")"
        if let notice = state.engineNotice { engineTitle += "（\(notice)）" }
        let engine = NSButton(title: engineTitle, target: self, action: #selector(switchEngine))
        engine.isBordered = false
        engine.font = .systemFont(ofSize: 11)
        engine.contentTintColor = state.canSwitchEngine ? .secondaryLabelColor : .tertiaryLabelColor
        engine.isEnabled = state.canSwitchEngine
        engine.refusesFirstResponder = true
        engine.toolTip = state.canSwitchEngine ? L("换用%@重新翻译（E）", state.engine.other.title) : L("在设置 → 翻译里填写大模型接口后可切换")

        var hints: [String] = []
        if state.canSwitchEngine { hints.append(L("E 换引擎")) }
        if state.targets.count > 1 { hints.append("⌘1–\(state.targets.count) " + L("语言")) }
        if state.scopes.count > 1 { hints.append(L("Tab 范围")) }
        hints += [L("空格 朗读"), L("⌘C 复制"), L("Esc 关闭")]
        let hint = caption(hints.joined(separator: " · "))
        hint.textColor = .tertiaryLabelColor
        hint.lineBreakMode = .byTruncatingTail
        hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [engine, spacer, hint])
        row.spacing = 6
        row.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
        return row
    }

    /// 词 / 句 / 行 切换。
    private func scopeRow(_ state: TranslatePopupState) -> NSView {
        let control = NSSegmentedControl(labels: state.scopes.map(\.title), trackingMode: .selectOne,
                                         target: self, action: #selector(scopeChanged(_:)))
        control.segmentStyle = .rounded
        control.controlSize = .small
        control.refusesFirstResponder = true
        control.selectedSegment = state.scopes.firstIndex(of: state.scope) ?? 0
        control.toolTip = L("切换翻译范围（Tab）")
        return control
    }

    private func headerRow(_ state: TranslatePopupState) -> NSView {
        let source = selectableLabel(state.source)
        switch state.kind {
        case .word: source.font = .systemFont(ofSize: 20, weight: .semibold)
        case .phrase: source.font = .systemFont(ofSize: 16, weight: .semibold)
        case .sentence:
            source.font = .systemFont(ofSize: 13)
            source.textColor = .secondaryLabelColor
            source.maximumNumberOfLines = 6
        }
        source.preferredMaxLayoutWidth = Self.contentWidth - 110

        let lang = caption("\(TranslateLanguage.shortName(state.sourceLanguage)) → \(TranslateLanguage.shortName(state.targetLanguage))")
        let pin = iconButton(isPinned ? "pin.fill" : "pin", label: L("固定（点击外部不关闭）"), action: #selector(togglePin(_:)))
        pinButton = pin
        pin.contentTintColor = isPinned ? .controlAccentColor : .secondaryLabelColor

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [source, spacer, lang, pin])
        row.alignment = .firstBaseline
        row.spacing = 8
        row.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
        return row
    }

    /// 音标 / 拼音 + 发音按钮。
    private func pronunciationRow(_ state: TranslatePopupState) -> NSView? {
        var views: [NSView] = []
        let isEnglish = TranslateLanguage.base(state.sourceLanguage) == "en"

        if isEnglish, state.kind != .sentence {
            let phonetics = state.dictionary?.phonetics ?? []
            let us = phonetics.first { $0.label == "美" } ?? phonetics.first { $0.label.isEmpty }
            let uk = phonetics.first { $0.label == "英" }
            views.append(speakChip(title: L("美"), phonetic: us?.text, action: #selector(speakUS)))
            views.append(speakChip(title: L("英"), phonetic: uk?.text ?? (us == nil ? nil : us?.text), action: #selector(speakUK)))
        } else {
            if let reading = state.reading ?? state.dictionary?.phonetics.first?.text, state.kind != .sentence {
                let label = selectableLabel(reading)
                label.font = .systemFont(ofSize: 13)
                label.textColor = .secondaryLabelColor
                views.append(label)
            }
            views.append(iconButton("speaker.wave.2", label: L("朗读原文（空格）"), action: #selector(speakSourceDefault)))
        }
        let row = NSStackView(views: views)
        row.spacing = 14
        row.alignment = .centerY
        return row
    }

    private func speakChip(title: String, phonetic: String?, action: Selector) -> NSView {
        let label = NSTextField(labelWithString: phonetic.map { "\(title) /\($0)/" } ?? title)
        label.font = .systemFont(ofSize: 13)
        label.textColor = .secondaryLabelColor
        label.isSelectable = true
        let button = iconButton("speaker.wave.2", label: L("%@式发音", title), action: action)
        let chip = NSStackView(views: [label, button])
        chip.spacing = 3
        chip.alignment = .centerY
        return chip
    }

    private func translationView(_ state: TranslatePopupState) -> NSView {
        if let text = state.translation {
            let label = selectableLabel(text)
            label.font = .systemFont(ofSize: state.kind == .sentence ? 15 : 17)
            label.preferredMaxLayoutWidth = Self.contentWidth
            translationLabel = label
            let speak = iconButton("speaker.wave.2", label: L("朗读译文（⇧空格）"), action: #selector(speakTranslation))
            let copy = iconButton("doc.on.doc", label: L("复制译文（⌘C）"), action: #selector(copyTranslation))
            let buttons = NSStackView(views: [speak, copy])
            buttons.spacing = 10
            let column = NSStackView(views: [label, buttons])
            column.orientation = .vertical
            column.alignment = .leading
            column.spacing = 6
            return column
        }
        let label = NSTextField(wrappingLabelWithString: state.error ?? L("翻译中…"))
        label.font = .systemFont(ofSize: 13)
        label.textColor = state.error == nil ? .secondaryLabelColor : .systemOrange
        label.preferredMaxLayoutWidth = Self.contentWidth
        return label
    }

    private func dictionaryView(_ body: String) -> NSView {
        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2
        paragraph.paragraphSpacing = 3
        textView.textStorage?.setAttributedString(NSAttributedString(string: body, attributes: [
            .font: NSFont.systemFont(ofSize: 12),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph,
        ]))
        textView.frame = NSRect(x: 0, y: 0, width: Self.contentWidth, height: 10)
        textView.layoutManager?.ensureLayout(for: textView.textContainer!)
        let used = textView.layoutManager?.usedRect(for: textView.textContainer!).height ?? 0
        textView.frame.size.height = used

        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = used > 200
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        textView.autoresizingMask = [.width]
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: min(200, ceil(used) + 2)).isActive = true
        return scroll
    }

    // MARK: - 小部件

    private func selectableLabel(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.isSelectable = true
        label.allowsEditingTextAttributes = false
        label.preferredMaxLayoutWidth = Self.contentWidth
        return label
    }

    private func caption(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func symbol(_ name: String, label: String) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
    }

    private func iconButton(_ name: String, label: String, action: Selector) -> NSButton {
        let button = NSButton(image: symbol(name, label: label) ?? NSImage(), target: self, action: action)
        button.isBordered = false
        button.bezelStyle = .inline
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = label
        button.refusesFirstResponder = true
        return button
    }

    private func addSeparator() {
        let box = NSBox()
        box.boxType = .separator
        box.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(box)
        box.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
    }
}

extension TranslatePopupController: NSTextViewDelegate {
    /// 回答里只有本 App 的内部链接可点（加载图片、展开思考过程）；任何链接都不交给系统打开。
    /// 点到图表图片（附件）时：按它身上的链接处理（打开大图）。
    func textView(_ textView: NSTextView, clickedOn cell: NSTextAttachmentCellProtocol, in cellFrame: NSRect, at charIndex: Int) {
        guard let storage = textView.textStorage, charIndex < storage.length,
              let link = storage.attribute(.link, at: charIndex, effectiveRange: nil) else { return }
        _ = self.textView(textView, clickedOnLink: link, at: charIndex)
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        switch ChatRenderer.handleClick(link, expanded: &expandedReasoning) {
        case .redraw: refreshChatInPlace()
        case .compact: if state?.isAnswering != true { onCompact?() }
        case .chart(let spec): ChartViewerController.show(spec)
        case .none: break
        }
        return true
    }
}

extension TranslatePopupController: NSTextFieldDelegate {
    /// 开始在追问框里打字就固定弹窗：鼠标移开、点别处都不会关掉正在写的问题。
    func controlTextDidBeginEditing(_ obj: Notification) {
        guard (obj.object as? NSTextField) === questionField, !isPinned else { return }
        isPinned = true
        pinButton?.image = symbol("pin.fill", label: L("固定"))
    }

    func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSTextField) === questionField else { return }
        let wasShowing = slashMenu.isShowing
        slashMenu.update(for: questionField.stringValue)
        if wasShowing != slashMenu.isShowing { resizeKeepingTop() }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard (obj.object as? NSTextField) === questionField, slashMenu.isShowing else { return }
        slashMenu.hide()
        resizeKeepingTop()
    }

    /// 命令联想打开时：↑↓ 选择，回车 / Tab 补全。
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if control === questionField, questionField.handleNewline(textView, selector) { return true }
        guard control === questionField, slashMenu.isShowing else { return false }
        let handled = slashMenu.handle(selector)
        if handled, !slashMenu.isShowing { resizeKeepingTop() }
        return handled
    }
}
