import AppKit
import SoketCore

@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private var recorders: [HotkeyAction: ShortcutRecorderView] = [:]
    private var errorLabels: [HotkeyAction: NSTextField] = [:]
    private let clipboard: ClipboardCoordinator?
    let agePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let countPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let imageSpacePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let ocrCheckbox = NSButton(checkboxWithTitle: L("识别图片中的文字（在本机完成，用于辨认和搜索）"), target: nil, action: nil)
    let usageLabel = NSTextField(labelWithString: "")
    let triggerPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let hoverPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    /// "翻译成"的三种语言：第一种必选，后两种可选"不使用"。
    let targetPopups = (0..<3).map { _ in NSPopUpButton(frame: .zero, pullsDown: false) }
    let accentPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let autoSpeakCheckbox = NSButton(checkboxWithTitle: L("查单词时自动朗读"), target: nil, action: nil)
    let enginePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let presetPopup = NSPopUpButton(frame: .zero, pullsDown: true)
    let baseURLField = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 22))
    let modelField = NSComboBox(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
    let fetchModelsButton = NSButton()
    let modelStatus = NSTextField(labelWithString: "")
    private var modelFetchTask: Task<Void, Never>?
    /// 上次成功获取列表时用的地址，地址没变就不重复请求。
    private var fetchedModelsFor: String?
    let apiKeyField = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 22))
    let apiKeyStatus = NSTextField(labelWithString: "")
    let llmFallbackCheckbox = NSButton(checkboxWithTitle: L("系统翻译不可用时自动改用大模型"), target: nil, action: nil)
    let chatHistoryCheckbox = NSButton(checkboxWithTitle: L("保存追问历史（只存在本机）"), target: nil, action: nil)
    private var clipboardObserver: NSObjectProtocol?

    init(clipboard: ClipboardCoordinator? = nil) {
        self.clipboard = clipboard
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 220),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = L("设置")
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildUI()
    }

    required init?(coder: NSCoder) { fatalError() }

    func present() {
        refresh()
        if let window { AppWindows.didShow(window) }
        window?.center()
        window?.makeKeyAndOrderFront(nil)
    }

    private func buildUI() {
        let tabs = SettingsTabController()
        tabs.tabStyle = .toolbar

        tabs.addTabViewItem(pane(L("通用"), symbol: "gearshape") { stack in
            self.buildGeneralSection(in: stack)
        })
        let screenshotActions: [HotkeyAction] = clipboard == nil ? HotkeyAction.allCases : [.region, .fullscreen, .window]
        tabs.addTabViewItem(pane(L("截图"), symbol: "camera.viewfinder") { stack in
            stack.addArrangedSubview(self.sectionHeader(L("快捷键")))
            stack.addArrangedSubview(self.hotkeyHint())
            for action in screenshotActions { stack.addArrangedSubview(self.hotkeyRow(action)) }
            let reset = NSButton(title: L("恢复默认快捷键"), target: self, action: #selector(self.resetDefaults))
            reset.bezelStyle = .rounded
            stack.addArrangedSubview(reset)
        })
        tabs.addTabViewItem(pane(L("翻译"), symbol: "character.bubble") { stack in
            self.buildTranslateSection(in: stack)
        })
        if clipboard != nil {
            tabs.addTabViewItem(pane(L("剪贴板"), symbol: "doc.on.clipboard") { stack in
                stack.addArrangedSubview(self.sectionHeader(L("快捷键")))
                stack.addArrangedSubview(self.hotkeyRow(.clipboardHistory))
                self.addSeparator(to: stack)
                self.buildClipboardSection(in: stack)
            })
        }
        window?.toolbarStyle = .preference
        window?.contentViewController = tabs
        tabs.fitWindow(animated: false)
    }

    /// 当前标签页（换界面语言重建窗口后回到同一页）。
    var selectedTab: Int {
        get { (window?.contentViewController as? NSTabViewController)?.selectedTabViewItemIndex ?? 0 }
        set { (window?.contentViewController as? NSTabViewController)?.selectedTabViewItemIndex = newValue }
    }

    private func buildGeneralSection(in stack: NSStackView) {
        stack.addArrangedSubview(sectionHeader(L("界面语言")))
        let current = SettingsStore.shared.uiLanguage
        let name: String
        if current == UILanguage.system {
            let resolved = SettingsStore.shared.resolvedUILanguage
            name = L("跟随系统") + "（" + (UILanguage.all.first { $0.code == resolved }?.nativeName ?? resolved) + "）"
        } else {
            name = UILanguage.all.first { $0.code == current }?.nativeName ?? current
        }
        let button = NSButton(title: name + "  ›", target: self, action: #selector(chooseUILanguage))
        button.bezelStyle = .rounded
        stack.addArrangedSubview(formRow(L("语言") + " · Language", button))
        let hint = NSTextField(wrappingLabelWithString: L("菜单、设置、翻译弹窗等界面文字使用的语言。和「翻译 → 翻译成」是两个设置：界面可以是英文，译文仍是中文。"))
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.preferredMaxLayoutWidth = 420
        stack.addArrangedSubview(hint)
    }

    @objc private func chooseUILanguage() {
        LanguagePickerController.present(over: window)
    }

    /// 一个标签页：竖排的内容，窗口高度随内容变化。
    private func pane(_ title: String, symbol: String, build: (NSStackView) -> Void) -> NSTabViewItem {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 20, right: 24)
        stack.translatesAutoresizingMaskIntoConstraints = false
        build(stack)

        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            container.widthAnchor.constraint(equalToConstant: SettingsTabController.width),
        ])
        let vc = NSViewController()
        vc.view = container
        vc.title = title
        let item = NSTabViewItem(viewController: vc)
        item.label = title
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        return item
    }

    private func hotkeyHint() -> NSView {
        let hint = NSTextField(wrappingLabelWithString: L("点击右侧按钮后按下新的组合键（需包含 ⌘、⌥ 或 ⌃）。按 Esc 取消录制。"))
        hint.textColor = .secondaryLabelColor
        hint.font = .systemFont(ofSize: 12)
        hint.preferredMaxLayoutWidth = 420
        return hint
    }

    private func hotkeyRow(_ action: HotkeyAction) -> NSView {
        let label = NSTextField(labelWithString: action.title)
        label.font = .systemFont(ofSize: 13)
        label.widthAnchor.constraint(equalToConstant: 80).isActive = true

        let recorder = ShortcutRecorderView(combo: SettingsStore.shared.combo(for: action))
        recorder.onRecordingChanged = { recording in
            if recording {
                HotkeyManager.shared.suspend()
            } else {
                // 录制结束（无论是否成功）后恢复已保存的快捷键
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if HotkeyManager.shared.isSuspended {
                            HotkeyManager.shared.registerAll(SettingsStore.shared.allCombos)
                        }
                    }
                }
            }
        }
        recorder.onRecord = { [weak self] combo in
            self?.handleRecorded(combo, for: action)
        }
        recorders[action] = recorder

        let error = NSTextField(labelWithString: "")
        error.textColor = .systemRed
        error.font = .systemFont(ofSize: 11)
        error.lineBreakMode = .byTruncatingTail
        error.widthAnchor.constraint(lessThanOrEqualToConstant: 220).isActive = true
        errorLabels[action] = error

        let row = NSStackView(views: [label, recorder, error])
        row.orientation = .horizontal
        row.spacing = 12
        row.alignment = .centerY
        return row
    }

    private func sectionHeader(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        return label
    }

    // MARK: - 剪贴板

    private func buildClipboardSection(in stack: NSStackView) {
        stack.addArrangedSubview(sectionHeader(L("历史记录")))

        for age in ClipboardRetention.MaxAge.allCases {
            agePopup.addItem(withTitle: age.title)
            agePopup.lastItem?.tag = age.rawValue
        }
        for n in ClipboardRetention.maxItemsOptions {
            countPopup.addItem(withTitle: L("%@ 条", "\(n)"))
            countPopup.lastItem?.tag = n
        }
        for bytes in ClipboardRetention.maxImageBytesOptions {
            imageSpacePopup.addItem(withTitle: bytes >= 1_000_000_000 ? "\(bytes / 1_000_000_000) GB" : "\(bytes / 1_000_000) MB")
            imageSpacePopup.lastItem?.tag = Int(bytes / 1_000_000)
        }
        for popup in [agePopup, countPopup, imageSpacePopup] {
            popup.target = self
            popup.action = #selector(retentionChanged)
        }
        stack.addArrangedSubview(formRow(L("保留时间"), agePopup))
        stack.addArrangedSubview(formRow(L("条数上限"), countPopup))
        stack.addArrangedSubview(formRow(L("图片总空间"), imageSpacePopup))

        let note = NSTextField(wrappingLabelWithString: L("超出任一限制时，自动从最旧的未固定记录开始清理；已固定的记录不会被自动清理。"))
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        note.preferredMaxLayoutWidth = 420
        stack.addArrangedSubview(note)

        ocrCheckbox.target = self
        ocrCheckbox.action = #selector(ocrToggled)
        stack.addArrangedSubview(ocrCheckbox)

        usageLabel.font = .systemFont(ofSize: 12)
        usageLabel.textColor = .secondaryLabelColor
        stack.addArrangedSubview(formRow(L("已使用"), usageLabel))

        let olderButton = NSButton(title: L("清空 7 天以前的记录…"), target: self, action: #selector(cleanOlder))
        let imagesButton = NSButton(title: L("清空图片…"), target: self, action: #selector(cleanImages))
        let allButton = NSButton(title: L("清空全部…"), target: self, action: #selector(cleanAll))
        for b in [olderButton, imagesButton, allButton] { b.bezelStyle = .rounded }
        let buttons = NSStackView(views: [olderButton, imagesButton, allButton])
        buttons.spacing = 8
        stack.addArrangedSubview(buttons)

        clipboardObserver = NotificationCenter.default.addObserver(
            forName: ClipboardManager.didChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshClipboard() }
        }
        refreshClipboard()
    }

    // MARK: - 翻译

    private func buildTranslateSection(in stack: NSStackView) {
        stack.addArrangedSubview(sectionHeader(L("取词")))

        for key in TapModifierKey.allCases {
            triggerPopup.addItem(withTitle: key.title)
            triggerPopup.lastItem?.representedObject = key.rawValue
        }
        for mod in HoverModifier.allCases {
            hoverPopup.addItem(withTitle: mod.title)
            hoverPopup.lastItem?.representedObject = mod.rawValue
        }
        for (i, popup) in targetPopups.enumerated() {
            if i > 0 {
                popup.addItem(withTitle: L("不使用"))
                popup.lastItem?.representedObject = ""
            }
            for lang in TranslateLanguage.all {
                popup.addItem(withTitle: lang.title)
                popup.lastItem?.representedObject = lang.code
            }
        }
        for (title, code) in [(L("美式"), "en-US"), (L("英式"), "en-GB")] {
            accentPopup.addItem(withTitle: title)
            accentPopup.lastItem?.representedObject = code
        }
        for control in [triggerPopup, hoverPopup, accentPopup, autoSpeakCheckbox] + targetPopups {
            control.target = self
            control.action = #selector(translateSettingChanged)
        }
        stack.addArrangedSubview(formRow(L("触发"), triggerPopup))
        stack.addArrangedSubview(formRow(L("悬停取词"), hoverPopup))
        for popup in targetPopups { popup.widthAnchor.constraint(equalToConstant: 120).isActive = true }
        let targetRow = NSStackView(views: targetPopups)
        targetRow.spacing = 6
        stack.addArrangedSubview(formRow(L("翻译成"), targetRow))
        let targetHint = NSTextField(wrappingLabelWithString: L("原文不管是什么语言（包括多种语言混排），都译成第一种；原文基本全是第一种语言时改译成第二种。弹窗上方可随时切换这几种语言。"))
        targetHint.font = .systemFont(ofSize: 11)
        targetHint.textColor = .secondaryLabelColor
        targetHint.preferredMaxLayoutWidth = 380
        stack.addArrangedSubview(formRow("", targetHint))
        stack.addArrangedSubview(formRow(L("英语发音"), accentPopup))
        stack.addArrangedSubview(autoSpeakCheckbox)

        // 大模型翻译（OpenAI 兼容接口）
        addSeparator(to: stack)
        stack.addArrangedSubview(sectionHeader(L("翻译引擎")))
        for engine in TranslateEngine.allCases {
            enginePopup.addItem(withTitle: engine == .apple ? L("系统翻译（本机、免费）") : L("大模型（懂术语和上下文）"))
            enginePopup.lastItem?.representedObject = engine.rawValue
        }
        for control in [enginePopup, llmFallbackCheckbox, chatHistoryCheckbox] {
            control.target = self
            control.action = #selector(translateSettingChanged)
        }
        stack.addArrangedSubview(formRow(L("翻译引擎"), enginePopup))

        baseURLField.placeholderString = "https://api.openai.com/v1"
        modelField.placeholderString = L("选择或输入模型名")
        modelField.completes = true
        modelField.numberOfVisibleItems = 12
        for field in [baseURLField, modelField] as [NSTextField] {
            field.widthAnchor.constraint(equalToConstant: 240).isActive = true
            field.target = self
            field.action = #selector(llmFieldsChanged)
        }
        baseURLField.delegate = self
        modelField.delegate = self
        presetPopup.addItem(withTitle: L("常用"))
        for preset in LLMTranslate.presets {
            presetPopup.addItem(withTitle: preset.title)
            presetPopup.lastItem?.representedObject = preset.baseURL
        }
        presetPopup.controlSize = .small
        presetPopup.target = self
        presetPopup.action = #selector(applyPreset)
        let urlRow = NSStackView(views: [baseURLField, presetPopup])
        urlRow.spacing = 6
        stack.addArrangedSubview(formRow(L("接口地址"), urlRow))
        fetchModelsButton.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: L("获取模型列表"))
        fetchModelsButton.bezelStyle = .rounded
        fetchModelsButton.controlSize = .small
        fetchModelsButton.toolTip = L("从接口地址获取模型列表")
        fetchModelsButton.target = self
        fetchModelsButton.action = #selector(fetchModelsClicked)
        let modelRow = NSStackView(views: [modelField, fetchModelsButton])
        modelRow.spacing = 6
        stack.addArrangedSubview(formRow(L("模型"), modelRow))
        modelStatus.font = .systemFont(ofSize: 11)
        modelStatus.textColor = .secondaryLabelColor
        modelStatus.lineBreakMode = .byTruncatingTail
        modelStatus.widthAnchor.constraint(lessThanOrEqualToConstant: 380).isActive = true
        let statusRow = NSStackView(views: [NSView(), modelStatus])
        statusRow.views.first?.widthAnchor.constraint(equalToConstant: 80).isActive = true
        statusRow.spacing = 12
        stack.addArrangedSubview(statusRow)

        apiKeyField.placeholderString = L("sk-…（本机模型可不填）")
        apiKeyField.widthAnchor.constraint(equalToConstant: 170).isActive = true
        apiKeyField.target = self
        apiKeyField.action = #selector(saveAPIKey)
        let saveKey = NSButton(title: L("保存"), target: self, action: #selector(saveAPIKey))
        saveKey.controlSize = .small
        apiKeyStatus.font = .systemFont(ofSize: 11)
        let keyRow = NSStackView(views: [apiKeyField, saveKey, apiKeyStatus])
        keyRow.spacing = 6
        stack.addArrangedSubview(formRow("API Key", keyRow))

        let glossaryButton = NSButton(title: L("编辑术语表…"), target: self, action: #selector(editGlossary))
        glossaryButton.controlSize = .small
        let extras = NSStackView(views: [llmFallbackCheckbox, glossaryButton])
        extras.spacing = 12
        stack.addArrangedSubview(extras)

        let viewHistory = NSButton(title: L("查看历史…"), target: self, action: #selector(openChatHistory))
        viewHistory.controlSize = .small
        let clearHistory = NSButton(title: L("清空…"), target: self, action: #selector(clearChatHistory))
        clearHistory.controlSize = .small
        let historyRow = NSStackView(views: [chatHistoryCheckbox, viewHistory, clearHistory])
        historyRow.spacing = 12
        stack.addArrangedSubview(historyRow)

        let note = NSTextField(wrappingLabelWithString: L("连按两次触发键：有选中文字时翻译选中内容，否则翻译鼠标下的词。按住悬停键把鼠标停在词上也会弹出翻译。翻译、词典和朗读都在本机完成，首次翻译某种语言时系统可能提示下载语言包。大模型使用 OpenAI 兼容接口（OpenAI、DeepSeek、OpenRouter、Ollama 等），文字会发送到你填写的地址，按该服务的规则计费；弹窗里按 E 可临时换另一个引擎。需要「辅助功能」权限；网页、PDF 等读不到文字的地方会截取鼠标附近区域识别，需要「录屏」权限。"))
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        note.preferredMaxLayoutWidth = 420
        stack.addArrangedSubview(note)
        refreshTranslate()
    }

    private func refreshTranslate() {
        let s = SettingsStore.shared
        select(triggerPopup, s.translateTrigger.rawValue)
        select(hoverPopup, s.translateHoverModifier.rawValue)
        let targets = s.translateTargets
        for (i, popup) in targetPopups.enumerated() {
            select(popup, i < targets.count ? targets[i] : "")
        }
        select(accentPopup, s.translateEnglishAccent)
        autoSpeakCheckbox.state = s.translateAutoSpeak ? .on : .off
        select(enginePopup, s.translateEngine.rawValue)
        baseURLField.stringValue = s.translateLLMBaseURL
        modelField.stringValue = s.translateLLMModel
        fetchModels(force: false)
        llmFallbackCheckbox.state = s.translateLLMFallback ? .on : .off
        chatHistoryCheckbox.state = s.translateChatHistory ? .on : .off
        refreshAPIKeyStatus()
    }

    private func refreshAPIKeyStatus() {
        let has = LLMKeychain.hasKey
        apiKeyStatus.stringValue = has ? L("已保存在钥匙串") : L("未填写")
        apiKeyStatus.textColor = .secondaryLabelColor
        apiKeyField.placeholderString = has ? L("已保存（输入新的可替换，清空后保存=删除）") : L("sk-…（本机模型可不填）")
    }

    @objc private func saveAPIKey() {
        let key = apiKeyField.stringValue
        if !LLMKeychain.write(key) { NSSound.beep() }
        apiKeyField.stringValue = ""
        refreshAPIKeyStatus()
        NotificationCenter.default.post(name: SettingsStore.translateSettingsDidChange, object: nil)
        fetchModels(force: true)  // 换了 Key 后重新取列表
    }

    @objc private func openChatHistory() {
        ChatHistoryWindowController.shared.show()
    }

    @objc private func clearChatHistory() {
        let alert = NSAlert()
        alert.messageText = L("清空全部追问历史？")
        alert.informativeText = L("共 %@ 条会话，删除后无法恢复。", "\(ChatHistory.shared.store.sessions.count)")
        alert.addButton(withTitle: L("清空"))
        alert.addButton(withTitle: L("取消"))
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        ChatHistory.shared.clear()
    }

    @objc private func editGlossary() {
        let alert = NSAlert()
        alert.messageText = L("术语表")
        alert.informativeText = L("每行一条：术语 = 译法（# 开头为注释）。只在用大模型翻译时生效，原文里出现的术语会按这里的译法翻译。")
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 360, height: 200)
        scroll.borderType = .bezelBorder
        let textView = scroll.documentView as! NSTextView
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        let current = SettingsStore.shared.translateGlossary
        textView.string = current.isEmpty ? L("# 例如：\nRAG = 检索增强生成\nagent = 智能体\n") : current
        alert.accessoryView = scroll
        alert.addButton(withTitle: L("保存"))
        alert.addButton(withTitle: L("取消"))
        alert.window.initialFirstResponder = textView
        guard let window else { return }
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            SettingsStore.shared.translateGlossary = textView.string
        }
    }

    private func select(_ popup: NSPopUpButton, _ value: String) {
        if let item = popup.itemArray.first(where: { $0.representedObject as? String == value }) {
            popup.select(item)
        }
    }

    @objc private func translateSettingChanged() {
        let s = SettingsStore.shared
        if let raw = triggerPopup.selectedItem?.representedObject as? String, let key = TapModifierKey(rawValue: raw) {
            s.translateTrigger = key
        }
        if let raw = hoverPopup.selectedItem?.representedObject as? String, let mod = HoverModifier(rawValue: raw) {
            s.translateHoverModifier = mod
        }
        let targets = targetPopups.compactMap { $0.selectedItem?.representedObject as? String }
        if targets != s.translateTargets { s.translateTargets = targets }
        // 去重后回显（比如第二种选成了和第一种一样）
        let saved = s.translateTargets
        for (i, popup) in targetPopups.enumerated() { select(popup, i < saved.count ? saved[i] : "") }
        if let code = accentPopup.selectedItem?.representedObject as? String { s.translateEnglishAccent = code }
        s.translateAutoSpeak = autoSpeakCheckbox.state == .on
        if let raw = enginePopup.selectedItem?.representedObject as? String, let engine = TranslateEngine(rawValue: raw) {
            s.translateEngine = engine
            if engine == .llm, !LLMTranslator.isConfigured { window?.makeFirstResponder(baseURLField) }
        }
        s.translateLLMFallback = llmFallbackCheckbox.state == .on
        s.translateChatHistory = chatHistoryCheckbox.state == .on
    }

    @objc private func llmFieldsChanged() {
        let s = SettingsStore.shared
        let url = baseURLField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = modelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if url != s.translateLLMBaseURL {
            s.translateLLMBaseURL = url
            fetchModels(force: false)
        }
        if model != s.translateLLMModel { s.translateLLMModel = model }
        baseURLField.textColor = url.isEmpty || LLMTranslate.endpoint(from: url) != nil ? .labelColor : .systemRed
    }

    @objc private func fetchModelsClicked() { fetchModels(force: true) }

    /// 从接口地址获取模型列表，填进模型下拉框。
    private func fetchModels(force: Bool) {
        let url = SettingsStore.shared.translateLLMBaseURL
        guard LLMTranslate.modelsEndpoint(from: url) != nil else {
            modelStatus.stringValue = url.isEmpty ? "" : L("接口地址格式不对")
            return
        }
        if !force, fetchedModelsFor == url { return }
        modelFetchTask?.cancel()
        modelStatus.stringValue = L("正在获取模型列表…")
        modelStatus.textColor = .secondaryLabelColor
        fetchModelsButton.isEnabled = false
        modelFetchTask = Task { [weak self] in
            do {
                let models = try await LLMTranslator.shared.fetchModels(baseURL: url)
                guard let self, !Task.isCancelled else { return }
                self.modelField.removeAllItems()
                self.modelField.addItems(withObjectValues: models)
                self.fetchedModelsFor = url
                self.modelStatus.stringValue = models.isEmpty
                    ? L("这个服务没有返回模型列表，请直接输入模型名")
                    : L("共 %@ 个模型，点右侧箭头选择，或直接输入", "\(models.count)")
                if models.count > 0, SettingsStore.shared.translateLLMModel.isEmpty {
                    self.window?.makeFirstResponder(self.modelField)
                }
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.modelStatus.stringValue = L("获取失败：%@（仍可手动输入模型名）", error.localizedDescription)
                self.modelStatus.textColor = .systemOrange
            }
            self?.fetchModelsButton.isEnabled = true
        }
    }

    @objc private func applyPreset() {
        guard let url = presetPopup.selectedItem?.representedObject as? String else { return }
        baseURLField.stringValue = url
        llmFieldsChanged()
        window?.makeFirstResponder(modelField)
    }

    private func addSeparator(to stack: NSStackView) {
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(separator)
        separator.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -48).isActive = true
        stack.setCustomSpacing(14, after: separator)
    }

    private func formRow(_ title: String, _ control: NSView) -> NSStackView {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 13)
        label.widthAnchor.constraint(equalToConstant: 80).isActive = true
        let row = NSStackView(views: [label, control])
        row.orientation = .horizontal
        row.spacing = 12
        row.alignment = .centerY
        return row
    }

    func refreshClipboard() {
        guard let clipboard else { return }
        let retention = SettingsStore.shared.clipboardRetention
        agePopup.selectItem(withTag: retention.maxAge.rawValue)
        if !countPopup.selectItem(withTag: retention.maxItems) { countPopup.selectItem(withTag: 500) }
        if !imageSpacePopup.selectItem(withTag: Int(retention.maxImageBytes / 1_000_000)) { imageSpacePopup.selectItem(withTag: 500) }
        ocrCheckbox.state = SettingsStore.shared.clipboardOCREnabled ? .on : .off
        usageLabel.stringValue = clipboard.manager.usage.summary
    }

    @objc private func retentionChanged() {
        let retention = ClipboardRetention(
            maxAge: ClipboardRetention.MaxAge(rawValue: agePopup.selectedTag()) ?? .days30,
            maxItems: countPopup.selectedTag(),
            maxImageBytes: Int64(imageSpacePopup.selectedTag()) * 1_000_000
        )
        SettingsStore.shared.clipboardRetention = retention  // 触发清理
        refreshClipboard()
    }

    @objc private func ocrToggled() {
        SettingsStore.shared.clipboardOCREnabled = ocrCheckbox.state == .on
    }

    @objc private func cleanOlder() { clipboard?.confirmCleanup(.olderThan7Days) }
    @objc private func cleanImages() { clipboard?.confirmCleanup(.images) }
    @objc private func cleanAll() { clipboard?.confirmCleanup(.all) }

    private func refresh() {
        refreshClipboard()
        refreshTranslate()
        for action in HotkeyAction.allCases {
            recorders[action]?.combo = SettingsStore.shared.combo(for: action)
            if let status = HotkeyManager.shared.failures[action] {
                errorLabels[action]?.stringValue = HotkeyManager.describe(status)
            } else {
                errorLabels[action]?.stringValue = ""
            }
        }
    }

    private func handleRecorded(_ combo: HotkeyCombo, for action: HotkeyAction) {
        let errorLabel = errorLabels[action]
        guard combo.isValidGlobalHotkey else {
            errorLabel?.stringValue = L("需要包含 ⌘、⌥ 或 ⌃ 修饰键")
            HotkeyManager.shared.registerAll(SettingsStore.shared.allCombos)
            return
        }
        if let other = HotkeyAction.allCases.first(where: { $0 != action && SettingsStore.shared.combo(for: $0) == combo }) {
            errorLabel?.stringValue = L("与「%@」冲突", other.title)
            HotkeyManager.shared.registerAll(SettingsStore.shared.allCombos)
            return
        }
        var candidate = SettingsStore.shared.allCombos
        candidate[action] = combo
        let failures = HotkeyManager.shared.registerAll(candidate)
        if let status = failures[action] {
            errorLabel?.stringValue = "\(combo.displayString)：\(HotkeyManager.describe(status))"
            HotkeyManager.shared.registerAll(SettingsStore.shared.allCombos)
            return
        }
        errorLabel?.stringValue = ""
        SettingsStore.shared.setCombo(combo, for: action)  // 会触发 didChange → AppDelegate 重新注册并刷新菜单
        recorders[action]?.combo = combo
    }

    @objc private func resetDefaults() {
        SettingsStore.shared.resetDefaults()
        refresh()
    }

    func windowWillClose(_ notification: Notification) {
        for r in recorders.values { r.stopRecording() }
    }
}

extension SettingsWindowController: NSComboBoxDelegate {
    /// 从下拉列表里选了模型就保存（此时 stringValue 还没更新，要从选中项取）。
    func comboBoxSelectionDidChange(_ notification: Notification) {
        guard let box = notification.object as? NSComboBox, box === modelField,
              box.indexOfSelectedItem >= 0, let model = box.objectValueOfSelectedItem as? String else { return }
        SettingsStore.shared.translateLLMModel = model
    }

    /// 地址和模型名边输入边保存（不用按回车）。
    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field === baseURLField || field === modelField else { return }
        llmFieldsChanged()
    }
}

/// 设置窗口的标签页：切换时窗口高度跟着内容变（保持顶边不动）。
final class SettingsTabController: NSTabViewController {
    static let width: CGFloat = 520

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        fitWindow(animated: true)
    }

    func fitWindow(animated: Bool) {
        guard let window = view.window ?? viewIfLoaded?.window,
              let content = tabView.selectedTabViewItem?.viewController?.view else { return }
        let size = content.fittingSize
        let contentRect = NSRect(x: 0, y: 0, width: Self.width, height: size.height)
        var frame = window.frameRect(forContentRect: contentRect)
        frame.origin.x = window.frame.minX
        frame.origin.y = window.frame.maxY - frame.height
        window.setFrame(frame, display: true, animate: animated && window.isVisible)
    }
}
