import AppKit

/// 追问输入框：可以多行。
/// - 回车发送；⇧回车 / ⌥回车 换行（粘贴多行文字也保留换行）。
/// - 高度跟着内容长，最多 `maxLines` 行，再多就在框里滚动。
/// - 高度变了会调用 `onHeightChange`（弹窗要跟着改大小，历史窗口要保持详情停在底部）。
final class ChatInputField: NSTextField {
    var maxLines = 6
    var onHeightChange: (() -> Void)?
    private var lastHeight: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        usesSingleLineMode = false
        cell?.wraps = true
        cell?.isScrollable = false
        lineBreakMode = .byWordWrapping
        maximumNumberOfLines = 0
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
    }

    required init?(coder: NSCoder) { fatalError() }

    private var lineHeight: CGFloat {
        let f = font ?? .systemFont(ofSize: NSFont.systemFontSize)
        return ceil(f.ascender - f.descender + f.leading)
    }

    override var intrinsicContentSize: NSSize {
        // 用当前正在编辑的文字算高度（编辑时 stringValue 还没同步）
        let oneLine = (cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: 10_000, height: 10_000)).height ?? lineHeight)
        var height = oneLine
        if bounds.width > 20, let measure = cell?.copy() as? NSCell {
            measure.stringValue = currentEditor()?.string ?? stringValue
            // 末尾是换行时，光标在新的一行上：也算一行
            if measure.stringValue.hasSuffix("\n") { measure.stringValue += " " }
            height = measure.cellSize(forBounds: NSRect(x: 0, y: 0, width: bounds.width, height: 10_000)).height
        }
        let maxHeight = oneLine + lineHeight * CGFloat(maxLines - 1)
        return NSSize(width: NSView.noIntrinsicMetric, height: min(max(height, oneLine), maxHeight))
    }

    /// 文字或宽度变了：重算高度，变了就通知。
    func refreshHeight() {
        invalidateIntrinsicContentSize()
        let h = intrinsicContentSize.height
        guard abs(h - lastHeight) > 0.5 else { return }
        lastHeight = h
        onHeightChange?()
        // 超过最大高度后让光标所在行可见
        if let editor = currentEditor() as? NSTextView { editor.scrollRangeToVisible(editor.selectedRange()) }
    }

    override func textDidChange(_ notification: Notification) {
        super.textDidChange(notification)
        refreshHeight()
    }

    override var stringValue: String {
        didSet { refreshHeight() }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = abs(newSize.width - frame.width) > 0.5
        super.setFrameSize(newSize)
        if widthChanged { refreshHeight() }
    }

    /// ⇧回车：换行（普通回车照常发送）。⌥回车系统本来就是换行。
    func handleNewline(_ textView: NSTextView, _ selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.insertNewline(_:)),
              NSApp.currentEvent?.modifierFlags.contains(.shift) == true else { return false }
        textView.insertNewlineIgnoringFieldEditor(nil)
        return true
    }
}
