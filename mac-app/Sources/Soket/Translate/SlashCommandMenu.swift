import AppKit
import SoketCore

/// 输入框上方的命令联想：输入 / 时列出可用命令，↑↓ 选择，回车或 Tab 补全，Esc 关闭，也可以直接点。
@MainActor
final class SlashCommandMenu: NSView {
    var onPick: ((ChatSlashCommand) -> Void)?
    private var items: [ChatSlashCommand] = []
    private var selection = 0
    private let stack = NSStackView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 1
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
        layer?.borderColor = NSColor.separatorColor.cgColor
    }

    var isShowing: Bool { !isHidden }

    /// 输入变化时调用：有匹配就显示。
    func update(for text: String) {
        let matches = ChatSlashCommand.suggestions(for: text)
        if matches != items { selection = 0 }
        items = matches
        isHidden = matches.isEmpty
        rebuild()
    }

    func hide() {
        items = []
        isHidden = true
    }

    /// 输入框的按键命令；处理了返回 true。
    func handle(_ selector: Selector) -> Bool {
        guard isShowing, !items.isEmpty else { return false }
        switch selector {
        case #selector(NSResponder.moveUp(_:)):
            selection = (selection - 1 + items.count) % items.count
        case #selector(NSResponder.moveDown(_:)):
            selection = (selection + 1) % items.count
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)):
            let picked = items[selection]
            hide()
            onPick?(picked)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            hide()
            return true
        default:
            return false
        }
        rebuild()
        return true
    }

    private func rebuild() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (i, cmd) in items.enumerated() {
            let row = CommandRow(cmd, selected: i == selection) { [weak self] in
                self?.hide()
                self?.onPick?(cmd)
            }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -12).isActive = true
        }
    }
}

/// 一行：命令名（等宽、强调色）+ 参数 + 说明。
private final class CommandRow: NSView {
    private let action: () -> Void
    private let selected: Bool

    init(_ cmd: ChatSlashCommand, selected: Bool, action: @escaping () -> Void) {
        self.action = action
        self.selected = selected
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        let name = NSTextField(labelWithString: cmd.name)
        name.font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
        name.textColor = .controlAccentColor
        let arg = NSTextField(labelWithString: [Self.argument(cmd), cmd.aliases.first.map { L("或 %@", $0) }]
            .compactMap { $0 }.joined(separator: "  "))
        arg.font = .systemFont(ofSize: 11)
        arg.textColor = .tertiaryLabelColor
        let summary = NSTextField(labelWithString: Self.summary(cmd))
        summary.font = .systemFont(ofSize: 12)
        summary.textColor = .secondaryLabelColor
        summary.lineBreakMode = .byTruncatingTail
        summary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [name, arg, summary])
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 5, left: 8, bottom: 5, right: 8)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    // 界面文字写成字面量，本地化检查才能找到
    private static func argument(_ cmd: ChatSlashCommand) -> String? {
        cmd == .compact ? L("[重点]") : cmd.argument
    }

    private static func summary(_ cmd: ChatSlashCommand) -> String {
        cmd == .compact ? L("压缩上下文：把较早的问答写成摘要，省流量和算力") : cmd.summary
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = selected ? NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor : NSColor.clear.cgColor
    }

    override func mouseDown(with event: NSEvent) { action() }
}
