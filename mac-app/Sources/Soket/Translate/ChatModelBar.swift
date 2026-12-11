import AppKit
import SoketCore

/// 追问输入框下面的一行：当前模型名 + 思考模式（自动 / 开 / 关）。
/// 弹窗和历史窗口各放一个；改了思考模式两边同步。
@MainActor
final class ChatModelBar: NSStackView {
    private let modelLabel = NSTextField(labelWithString: "")
    private let thinkingPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private var observer: NSObjectProtocol?

    private static let modes: [LLMThinking] = [.auto, .on, .off]

    init() {
        super.init(frame: .zero)
        orientation = .horizontal
        spacing = 6
        alignment = .centerY

        modelLabel.font = .systemFont(ofSize: 11)
        modelLabel.textColor = .secondaryLabelColor
        modelLabel.lineBreakMode = .byTruncatingMiddle
        modelLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        thinkingPopup.controlSize = .small
        thinkingPopup.font = .systemFont(ofSize: 11)
        thinkingPopup.isBordered = false
        thinkingPopup.refusesFirstResponder = true
        thinkingPopup.target = self
        thinkingPopup.action = #selector(thinkingChanged)

        addArrangedSubview(modelLabel)
        addArrangedSubview(thinkingPopup)
        addArrangedSubview(NSView())
        refresh()
        observer = NotificationCenter.default.addObserver(forName: SettingsStore.chatThinkingDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// 重读模型名和思考模式（也用于换界面语言后更新文字）。
    func refresh() {
        let model = SettingsStore.shared.translateLLMModel.trimmingCharacters(in: .whitespaces)
        modelLabel.stringValue = "◆ " + (model.isEmpty ? L("未设置模型") : model)
        modelLabel.toolTip = L("当前模型（在设置 → 翻译里更换）")
        thinkingPopup.removeAllItems()
        for mode in Self.modes { thinkingPopup.addItem(withTitle: Self.title(mode)) }
        thinkingPopup.selectItem(at: Self.modes.firstIndex(of: SettingsStore.shared.chatThinking) ?? 0)
        thinkingPopup.toolTip = L("思考模式：开启后模型先推理再回答，更慢但更深入；自动按模型默认。不是所有模型都支持。")
    }

    static func title(_ mode: LLMThinking) -> String {
        switch mode {
        case .auto: return L("思考：自动")
        case .on: return L("思考：开启")
        case .off: return L("思考：关闭")
        }
    }

    @objc private func thinkingChanged() {
        let index = thinkingPopup.indexOfSelectedItem
        guard Self.modes.indices.contains(index) else { return }
        SettingsStore.shared.chatThinking = Self.modes[index]
    }
}
