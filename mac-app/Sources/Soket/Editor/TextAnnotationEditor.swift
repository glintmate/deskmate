import AppKit
import SoketCore

/// 行内文字输入框。基于 NSTextView，中文输入法可以正常使用。
@MainActor
final class TextAnnotationEditor: NSTextView {
    var onCommit: (() -> Void)?
    let fontSize: CGFloat
    let color: RGBAColor
    private let maxWidth: CGFloat

    init(origin: CGPoint, fontSize: CGFloat, color: RGBAColor, maxWidth: CGFloat, initialText: String = "") {
        self.fontSize = fontSize
        self.color = color
        self.maxWidth = max(40, maxWidth)
        let font = Drawing.textFont(size: fontSize)
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let frame = NSRect(x: origin.x, y: origin.y, width: max(fontSize, 20), height: lineHeight)
        let container = NSTextContainer(containerSize: NSSize(width: self.maxWidth, height: .greatestFiniteMagnitude))
        container.widthTracksTextView = false
        container.lineFragmentPadding = 0
        let layout = NSLayoutManager()
        layout.addTextContainer(container)
        let storage = NSTextStorage()
        storage.addLayoutManager(layout)
        super.init(frame: frame, textContainer: container)

        drawsBackground = false
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        isHorizontallyResizable = true
        isVerticallyResizable = true
        textContainerInset = .zero
        minSize = NSSize(width: 20, height: lineHeight)
        maxSize = NSSize(width: self.maxWidth, height: .greatestFiniteMagnitude)
        self.font = font
        textColor = color.nsColor
        insertionPointColor = color.nsColor
        typingAttributes = Drawing.textAttributes(size: fontSize, color: color)
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isContinuousSpellCheckingEnabled = false

        wantsLayer = true
        layer?.borderColor = NSColor(white: 1, alpha: 0.7).cgColor
        layer?.borderWidth = 1

        if !initialText.isEmpty {
            string = initialText
        }
        fitToText()
    }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        self.fontSize = 16; self.color = .red; self.maxWidth = 200
        super.init(frame: frameRect, textContainer: container)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func keyDown(with event: NSEvent) {
        let isReturn = event.keyCode == UInt16(KeyCodes.returnKey) || event.keyCode == UInt16(KeyCodes.keypadEnter)
        if isReturn && event.modifierFlags.contains(.command) && !hasMarkedText() {
            onCommit?()
            return
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let isReturn = event.keyCode == UInt16(KeyCodes.returnKey) || event.keyCode == UInt16(KeyCodes.keypadEnter)
        if isReturn && event.modifierFlags.contains(.command) && !hasMarkedText() {
            onCommit?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Esc：结束编辑（保留文字），不关闭截图。
    override func cancelOperation(_ sender: Any?) {
        if hasMarkedText() {
            super.cancelOperation(sender)
            return
        }
        onCommit?()
    }

    override func didChangeText() {
        super.didChangeText()
        fitToText()
    }

    func measuredSize() -> CGSize {
        guard let lm = layoutManager, let tc = textContainer else { return .zero }
        lm.ensureLayout(for: tc)
        let used = lm.usedRect(for: tc)
        return CGSize(width: ceil(used.width), height: ceil(used.height))
    }

    private func fitToText() {
        let size = measuredSize()
        let w = min(maxWidth, max(size.width + fontSize * 0.6, 20))
        let h = max(size.height, minSize.height)
        setFrameSize(NSSize(width: w, height: h))
    }
}
