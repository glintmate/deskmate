import AppKit
import SoketCore

/// "选择界面语言"窗口：搜索框 + 三列语言卡片（本语言名 + 英文名），当前语言带 ✓ 和高亮。
@MainActor
final class LanguagePickerController: NSWindowController, NSSearchFieldDelegate {
    private static var current: LanguagePickerController?

    /// - Parameter parent: 有父窗口时以表单形式弹出，否则单独显示。
    static func present(over parent: NSWindow?) {
        current?.close()
        let picker = LanguagePickerController()
        current = picker
        if let parent {
            parent.beginSheet(picker.window!) { _ in current = nil }
        } else {
            if let w = picker.window { AppWindows.didShow(w) }
            picker.window?.center()
            picker.showWindow(nil)
        }
        picker.window?.makeFirstResponder(picker.searchField)
    }

    private let searchField = NSSearchField()
    private let grid = NSStackView()
    private var selected: String { SettingsStore.shared.uiLanguage }

    private static let columns = 3
    private static let cardSize = NSSize(width: 200, height: 62)

    private init() {
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 680, height: 420),
                             styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: true)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        super.init(window: window)
        buildUI()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func buildUI() {
        guard let content = window?.contentView else { return }

        // 标题同时用当前语言和英文，看不懂当前语言的人也能找到
        let title = NSTextField(labelWithString: L("选择界面语言"))
        title.font = .systemFont(ofSize: 22, weight: .bold)
        let subtitle = NSTextField(labelWithString: "Choose your language")
        subtitle.font = .systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor
        let close = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: L("关闭"))!, target: self, action: #selector(dismiss))
        close.isBordered = false
        close.contentTintColor = .secondaryLabelColor
        close.keyEquivalent = "\u{1b}"
        let titleStack = NSStackView(views: [title, subtitle])
        titleStack.orientation = .vertical
        titleStack.alignment = .leading
        titleStack.spacing = 2
        let header = NSStackView(views: [titleStack, NSView(), close])
        header.alignment = .top

        searchField.placeholderString = L("搜索语言") + " / Search"
        searchField.controlSize = .large
        searchField.font = .systemFont(ofSize: 14)
        searchField.delegate = self
        searchField.target = self
        searchField.action = #selector(filter)
        searchField.sendsSearchStringImmediately = true

        grid.orientation = .vertical
        grid.alignment = .leading
        grid.spacing = 10

        let stack = NSStackView(views: [header, searchField, grid])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 18
        stack.edgeInsets = NSEdgeInsets(top: 34, left: 28, bottom: 28, right: 28)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        let width = Self.cardSize.width * CGFloat(Self.columns) + 10 * CGFloat(Self.columns - 1)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor),
            header.widthAnchor.constraint(equalToConstant: width),
            searchField.widthAnchor.constraint(equalToConstant: width),
        ])
        reloadCards()
    }

    /// 卡片列表：第一项"跟随系统"，然后是所有界面语言。
    private func reloadCards() {
        grid.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let query = searchField.stringValue
        let systemResolved = UILanguage.resolve(UILanguage.system, preferred: Locale.preferredLanguages)
        let systemName = UILanguage.all.first { $0.code == systemResolved }?.nativeName ?? "English"
        var entries: [(code: String, native: String, english: String)] = []
        let followSystem = (L("跟随系统"), "System default · \(systemName)")
        if query.isEmpty || [followSystem.0, followSystem.1, "system"].contains(where: { $0.localizedCaseInsensitiveContains(query) }) {
            entries.append((UILanguage.system, followSystem.0, followSystem.1))
        }
        for lang in UILanguage.all where lang.matches(query) {
            entries.append((lang.code, lang.nativeName, lang.englishName))
        }

        if entries.isEmpty {
            let empty = NSTextField(labelWithString: L("没有匹配的语言"))
            empty.textColor = .secondaryLabelColor
            grid.addArrangedSubview(empty)
        }
        for start in stride(from: 0, to: entries.count, by: Self.columns) {
            let cards = entries[start..<min(start + Self.columns, entries.count)].map { e -> NSView in
                let card = LanguageCard(native: e.native, english: e.english, isSelected: e.code == selected)
                card.onClick = { [weak self] in self?.choose(e.code) }
                card.widthAnchor.constraint(equalToConstant: Self.cardSize.width).isActive = true
                card.heightAnchor.constraint(equalToConstant: Self.cardSize.height).isActive = true
                return card
            }
            let row = NSStackView(views: cards)
            row.spacing = 10
            grid.addArrangedSubview(row)
        }
        window?.setContentSize(NSSize(width: window?.frame.width ?? 680,
                                      height: (window?.contentView?.subviews.first?.fittingSize.height ?? 400)))
    }

    @objc private func filter() { reloadCards() }

    private func choose(_ code: String) {
        SettingsStore.shared.uiLanguage = code
        dismiss()
    }

    @objc private func dismiss() {
        guard let window else { return }
        if let parent = window.sheetParent { parent.endSheet(window) } else { window.close() }
        Self.current = nil
    }
}

/// 一张语言卡片：上面本语言名，下面英文名；选中时浅色强调底 + ✓，鼠标悬停时浅灰底。
private final class LanguageCard: NSView {
    var onClick: (() -> Void)?
    private let isSelected: Bool
    private var isHovered = false { didSet { needsDisplay = true } }

    init(native: String, english: String, isSelected: Bool) {
        self.isSelected = isSelected
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(.button)
        setAccessibilityLabel("\(native), \(english)")
        setAccessibilitySelected(isSelected)

        let nativeLabel = NSTextField(labelWithString: native)
        nativeLabel.font = .systemFont(ofSize: 15, weight: .medium)
        let englishLabel = NSTextField(labelWithString: english)
        englishLabel.font = .systemFont(ofSize: 12)
        englishLabel.textColor = .secondaryLabelColor
        for l in [nativeLabel, englishLabel] {
            l.lineBreakMode = .byTruncatingTail
            l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let texts = NSStackView(views: [nativeLabel, englishLabel])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 3
        var views: [NSView] = [texts, NSView()]
        if isSelected {
            let check = NSImageView(image: NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)!)
            check.symbolConfiguration = .init(pointSize: 14, weight: .semibold)
            check.contentTintColor = .controlAccentColor
            views.append(check)
        }
        let row = NSStackView(views: views)
        row.alignment = .centerY
        row.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 14)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateLayer() {
        if isSelected {
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor
        } else if isHovered {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
        }
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }
}
