import AppKit
import SoketCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var actionItems: [HotkeyAction: NSMenuItem] = [:]
    private var settingsWindow: SettingsWindowController?
    private let coordinator = CaptureCoordinator()
    private let clipboard = ClipboardCoordinator()
    private var pauseClipboardItem: NSMenuItem?
    private lazy var translate = TranslateCoordinator(clipboard: clipboard.manager)
    private var translateItem: NSMenuItem?

    /// 设置、追问历史开着时 App 会出现在程序坞；点图标把窗口拿到前面。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        _ = AppWindows.reopen()
        return false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        L10n.setLanguage(SettingsStore.shared.resolvedUILanguage)
        MainMenu.install()
        clipboard.start()
        translate.start()
        setupStatusItem()

        HotkeyManager.shared.onTrigger = { [weak self] action in
            guard let self else { return }
            if action == .clipboardHistory {
                self.clipboard.togglePicker()
            } else {
                self.coordinator.start(action)
            }
        }
        applyHotkeys()
        // 开发用：open 我的工具.app --args --show-history 直接打开追问历史窗口
        if CommandLine.arguments.contains("--show-history") {
            DispatchQueue.main.async { ChatHistoryWindowController.shared.show() }
            // --snapshot <文件>：两秒后把历史窗口画成 PNG（开发时检查界面用，不需要录屏权限）
            if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
                let path = CommandLine.arguments[i + 1]
                // --input <文字>：先在追问框里填上（比如 "/" 看命令联想）
                let input = CommandLine.arguments.firstIndex(of: "--input").flatMap {
                    $0 + 1 < CommandLine.arguments.count ? CommandLine.arguments[$0 + 1] : nil
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    ChatHistoryWindowController.shared.snapshot(to: URL(fileURLWithPath: path), input: input)
                }
            }
        }
        NotificationCenter.default.addObserver(
            forName: SettingsStore.uiLanguageDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyUILanguage() }
        }
        // "跟随系统"时，系统语言变了也跟着变
        NotificationCenter.default.addObserver(
            forName: NSLocale.currentLocaleDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard SettingsStore.shared.uiLanguage == UILanguage.system else { return }
                self?.applyUILanguage()
            }
        }
        NotificationCenter.default.addObserver(
            forName: SettingsStore.didChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyHotkeys() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        clipboard.manager.flush()
        HotkeyManager.shared.unregisterAll()
    }

    // MARK: - 界面语言

    /// 换界面语言：菜单马上重建；打开着的设置窗口在同一页重建；其他窗口下次打开时生效。
    private func applyUILanguage() {
        let language = SettingsStore.shared.resolvedUILanguage
        guard language != L10n.language else { return }
        L10n.setLanguage(language)
        MainMenu.install()
        setupStatusItem()
        applyHotkeys()
        ChatHistoryWindowController.reset()
        clipboard.languageDidChange()
        if let old = settingsWindow {
            let wasVisible = old.window?.isVisible == true
            let tab = old.selectedTab
            let frame = old.window?.frame
            old.window?.orderOut(nil)
            settingsWindow = SettingsWindowController(clipboard: clipboard)
            if wasVisible {
                settingsWindow?.present()
                settingsWindow?.selectedTab = tab
                if let frame { settingsWindow?.window?.setFrameTopLeftPoint(NSPoint(x: frame.minX, y: frame.maxY)) }
            }
        }
    }

    @objc private func openLanguagePicker() {
        LanguagePickerController.present(over: nil)
    }

    // MARK: - 菜单栏

    private func setupStatusItem() {
        if statusItem == nil {
            statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        }
        actionItems.removeAll()
        if let button = statusItem.button {
            let image = NSImage(systemSymbolName: "scissors", accessibilityDescription: L("我的工具"))
            image?.isTemplate = true
            button.image = image
            button.toolTip = L("我的工具 · 截图")
        }

        let menu = NSMenu()
        menu.delegate = self
        for action in HotkeyAction.screenshotActions {
            let item = NSMenuItem(title: action.title, action: #selector(captureFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = action.rawValue
            menu.addItem(item)
            actionItems[action] = item
        }
        let delayed = NSMenuItem(title: L("延时 3 秒截图"), action: #selector(captureWithCountdown), keyEquivalent: "")
        delayed.target = self
        delayed.toolTip = L("倒数 3 秒再截：先点这里，再打开要截的菜单、右键菜单或下拉框")
        menu.addItem(delayed)
        menu.addItem(.separator())
        let history = NSMenuItem(title: menuTitle(for: .clipboardHistory), action: #selector(openClipboardHistory), keyEquivalent: "")
        history.target = self
        menu.addItem(history)
        actionItems[.clipboardHistory] = history
        let pause = NSMenuItem(title: L("暂停记录剪贴板"), action: #selector(togglePauseClipboard), keyEquivalent: "")
        pause.target = self
        menu.addItem(pause)
        pauseClipboardItem = pause
        let cleanupItem = NSMenuItem(title: L("清理剪贴板历史"), action: nil, keyEquivalent: "")
        let cleanupMenu = NSMenu()
        for (title, tag) in [(L("清空 7 天以前的记录…"), 0), (L("清空图片…"), 1), (L("清空全部…"), 2)] {
            let mi = NSMenuItem(title: title, action: #selector(cleanClipboardHistory(_:)), keyEquivalent: "")
            mi.target = self
            mi.tag = tag
            cleanupMenu.addItem(mi)
        }
        cleanupItem.submenu = cleanupMenu
        menu.addItem(cleanupItem)
        menu.addItem(.separator())
        let translateItem = NSMenuItem(title: L("取词翻译"), action: #selector(translateSelection), keyEquivalent: "")
        translateItem.target = self
        menu.addItem(translateItem)
        self.translateItem = translateItem
        let chatHistoryItem = NSMenuItem(title: L("追问历史…"), action: #selector(openChatHistory), keyEquivalent: "")
        chatHistoryItem.target = self
        menu.addItem(chatHistoryItem)
        menu.addItem(.separator())
        let settings = NSMenuItem(title: L("设置…"), action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        // 不管当前是什么语言，都带上英文 "Language"，选错语言也能找回来
        let languageTitle = L("界面语言") == "Language" ? "Language…" : L("界面语言") + " · Language…"
        let language = NSMenuItem(title: languageTitle, action: #selector(openLanguagePicker), keyEquivalent: "")
        language.target = self
        language.image = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
        menu.addItem(language)
        let about = NSMenuItem(title: L("关于我的工具"), action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        menu.addItem(about)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: L("退出"), action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        statusItem.menu = menu
        refreshMenuShortcuts()
    }

    private func refreshMenuShortcuts() {
        let failures = HotkeyManager.shared.failures
        for (action, item) in actionItems {
            let combo = SettingsStore.shared.combo(for: action)
            item.keyEquivalent = combo.menuKeyEquivalent
            item.keyEquivalentModifierMask = NSEvent.ModifierFlags(rawValue: combo.cocoaModifierFlags)
            let title = menuTitle(for: action)
            if failures[action] != nil {
                item.title = L("%@（快捷键 %@ 未生效）", title, combo.displayString)
            } else if combo.menuKeyEquivalent.isEmpty {
                item.title = "\(title)  \(combo.displayString)"
            } else {
                item.title = title
            }
        }
        pauseClipboardItem?.state = clipboard.isPaused ? .on : .off
        let trigger = SettingsStore.shared.translateTrigger
        translateItem?.title = trigger == .off ? L("取词翻译") : L("取词翻译") + "  " + trigger.shortTitle
    }

    private func applyHotkeys() {
        HotkeyManager.shared.registerAll(SettingsStore.shared.allCombos)
        refreshMenuShortcuts()
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshMenuShortcuts()
    }

    private func menuTitle(for action: HotkeyAction) -> String {
        action == .clipboardHistory ? L("剪贴板历史…") : action.title
    }

    @objc private func openClipboardHistory() {
        // 等菜单关闭后再显示，面板不激活本 App，前台 App 保持不变
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.clipboard.togglePicker() }
        }
    }

    @objc private func togglePauseClipboard() {
        clipboard.isPaused.toggle()
        pauseClipboardItem?.state = clipboard.isPaused ? .on : .off
    }

    @objc private func cleanClipboardHistory(_ sender: NSMenuItem) {
        let request: ClipboardCoordinator.CleanupRequest = [.olderThan7Days, .images, .all][sender.tag]
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.clipboard.confirmCleanup(request) }
        }
    }

    @objc private func captureFromMenu(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let action = HotkeyAction(rawValue: raw) else { return }
        // 等菜单淡出后再截图，避免把菜单本身截进去
        coordinator.start(action, delay: 0.25)
    }

    @objc private func captureWithCountdown() {
        coordinator.startCountdown(.region)
    }

    @objc private func translateSelection() {
        // 状态栏菜单不会激活本 App，菜单关闭后前台 App 的选中内容仍在
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.translate.lookup() }
        }
    }

    @objc private func openChatHistory() {
        ChatHistoryWindowController.shared.show()
    }

    /// ⌘, 打开设置：主菜单、菜单栏菜单、翻译弹窗、剪贴板面板都走这里。
    static func showSettings() {
        (NSApp.delegate as? AppDelegate)?.openSettings()
    }

    @objc func openSettings() {
        if settingsWindow == nil { settingsWindow = SettingsWindowController(clipboard: clipboard) }
        settingsWindow?.present()
    }

    @objc private func showAbout() {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
        let credits = NSAttributedString(
            string: L("截图标注、取词翻译与 AI 追问、剪贴板历史。"),
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]
        )
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: L("我的工具"),
            .applicationVersion: version,
            .version: "",
            .credits: credits,
        ])
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
