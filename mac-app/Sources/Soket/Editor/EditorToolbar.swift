import AppKit
import SoketCore

enum ToolbarCommand {
    case tool(AnnotationTool)
    case color(RGBAColor)
    case stroke(StrokeSize)
    case undo, redo, save, copy, ocr, cancel, done
}

/// 选区下方的编辑工具栏。
@MainActor
final class EditorToolbar: NSView {
    var onCommand: ((ToolbarCommand) -> Void)?
    /// 悬停提示（自绘，因为系统 tooltip 窗口层级低于遮罩窗口）。
    var onHover: ((String?, NSView) -> Void)?

    static let palette: [(RGBAColor, String)] = [
        (.red, L("红")), (.yellow, L("黄")), (.green, L("绿")), (.blue, L("蓝")), (.white, L("白")), (.black, L("黑")),
    ]

    private var toolButtons: [AnnotationTool: ToolbarIconButton] = [:]
    private var colorButtons: [ColorSwatchButton] = []
    private var strokeButtons: [StrokeSizeButton] = []
    private var undoButton: ToolbarIconButton!
    private var redoButton: ToolbarIconButton!
    private let stack = NSStackView()
    private var styleViews: [NSView] = []

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.13, alpha: 0.94).cgColor
        layer?.cornerRadius = 8
        layer?.borderColor = NSColor(white: 1, alpha: 0.12).cgColor
        layer?.borderWidth = 1

        stack.orientation = .horizontal
        stack.spacing = 2
        stack.alignment = .centerY
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        let tools: [(AnnotationTool, ToolbarIcon, String)] = [
            (.rectangle, .symbol("rectangle", fallback: "□"), L("矩形")),
            (.ellipse, .symbol("circle", fallback: "○"), L("椭圆")),
            (.arrow, .symbol("arrow.up.right", fallback: "↗"), L("箭头")),
            (.pen, .symbol("pencil.tip", fallback: "✎"), L("画笔")),
            (.text, .glyph("T"), L("文字")),
            (.mosaic, .symbol("checkerboard.rectangle", fallback: "▦"), L("马赛克")),
            (.number, .symbol("1.circle", fallback: "①"), L("序号")),
        ]
        for (tool, icon, tip) in tools {
            let b = makeButton(icon: icon, tip: tip) { [weak self] in
                self?.onCommand?(.tool(tool))
            }
            toolButtons[tool] = b
            stack.addArrangedSubview(b)
        }

        addSeparator()
        for (color, name) in Self.palette {
            let b = ColorSwatchButton(color: color)
            b.hint = name
            b.onClick = { [weak self] in self?.onCommand?(.color(color)) }
            b.onHover = { [weak self] inside, v in self?.onHover?(inside ? name : nil, v) }
            colorButtons.append(b)
            stack.addArrangedSubview(b)
            styleViews.append(b)
        }
        let strokeNames = [L("细"), L("中"), L("粗")]
        for size in StrokeSize.allCases {
            let b = StrokeSizeButton(size: size)
            let name = strokeNames[size.rawValue]
            b.onClick = { [weak self] in self?.onCommand?(.stroke(size)) }
            b.onHover = { [weak self] inside, v in self?.onHover?(inside ? name : nil, v) }
            strokeButtons.append(b)
            stack.addArrangedSubview(b)
            styleViews.append(b)
        }

        addSeparator()
        undoButton = makeButton(symbol: "arrow.uturn.backward", tip: L("撤销 ⌘Z"), fallback: "↶") { [weak self] in self?.onCommand?(.undo) }
        redoButton = makeButton(symbol: "arrow.uturn.forward", tip: L("重做 ⇧⌘Z"), fallback: "↷") { [weak self] in self?.onCommand?(.redo) }
        stack.addArrangedSubview(undoButton)
        stack.addArrangedSubview(redoButton)

        addSeparator()
        stack.addArrangedSubview(makeButton(symbol: "square.and.arrow.down", tip: L("保存"), fallback: "⤓") { [weak self] in self?.onCommand?(.save) })
        stack.addArrangedSubview(makeButton(symbol: "doc.on.doc", tip: L("复制"), fallback: "⎘") { [weak self] in self?.onCommand?(.copy) })
        stack.addArrangedSubview(makeButton(icon: .circledGlyph("A"), tip: L("转文字")) { [weak self] in self?.onCommand?(.ocr) })

        addSeparator()
        let cancel = makeButton(symbol: "xmark", tip: L("取消 Esc"), fallback: "✕") { [weak self] in self?.onCommand?(.cancel) }
        cancel.normalTint = NSColor.systemRed.blended(withFraction: 0.2, of: .white) ?? .systemRed
        stack.addArrangedSubview(cancel)
        let done = makeButton(symbol: "checkmark", tip: L("完成（复制）↩"), fallback: "✓") { [weak self] in self?.onCommand?(.done) }
        done.normalTint = NSColor.systemGreen.blended(withFraction: 0.2, of: .white) ?? .systemGreen
        stack.addArrangedSubview(done)

        setFrameSize(stack.fittingSize)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // 吃掉工具栏空白处的点击，避免落到遮罩视图
    override func mouseDown(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}

    private func addSeparator() {
        let sep = NSView()
        sep.wantsLayer = true
        sep.layer?.backgroundColor = NSColor(white: 1, alpha: 0.18).cgColor
        sep.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            sep.widthAnchor.constraint(equalToConstant: 1),
            sep.heightAnchor.constraint(equalToConstant: 18),
        ])
        stack.addArrangedSubview(sep)
        stack.setCustomSpacing(6, after: stack.arrangedSubviews[max(0, stack.arrangedSubviews.count - 2)])
        stack.setCustomSpacing(6, after: sep)
    }

    private func makeButton(symbol: String, tip: String, fallback: String, action: @escaping () -> Void) -> ToolbarIconButton {
        makeButton(icon: .symbol(symbol, fallback: fallback), tip: tip, action: action)
    }

    private func makeButton(icon: ToolbarIcon, tip: String, action: @escaping () -> Void) -> ToolbarIconButton {
        let b = ToolbarIconButton(icon: icon)
        b.toolTip = tip
        b.setAccessibilityLabel(tip)
        b.onClick = action
        b.onHover = { [weak self] inside, v in self?.onHover?(inside ? tip : nil, v) }
        return b
    }

    func update(tool: AnnotationTool?, color: RGBAColor, stroke: StrokeSize, canUndo: Bool, canRedo: Bool) {
        for (t, b) in toolButtons { b.isSelected = (t == tool) }
        for b in colorButtons { b.isSelected = (b.color == color) }
        for b in strokeButtons { b.isSelected = (b.size == stroke) }
        undoButton.isEnabled = canUndo
        redoButton.isEnabled = canRedo
    }
}

// MARK: - 按钮

@MainActor
class ToolbarControl: NSView {
    var onClick: (() -> Void)?
    var onHover: ((Bool, NSView) -> Void)?
    var hint: String?
    var isSelected = false { didSet { needsDisplay = true } }
    var isEnabled = true { didSet { needsDisplay = true } }
    private var isHovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 28, height: 28) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        NSCursor.arrow.set()
        onHover?(true, self)
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        onHover?(false, self)
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard isEnabled else { return }
        let p = convert(event.locationInWindow, from: nil)
        if bounds.contains(p) { onClick?() }
    }

    override func rightMouseDown(with event: NSEvent) {}

    func drawBackground() {
        let r = bounds.insetBy(dx: 1, dy: 1)
        if isSelected {
            NSColor.controlAccentColor.withAlphaComponent(0.85).setFill()
            NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5).fill()
        } else if isHovering && isEnabled {
            NSColor(white: 1, alpha: 0.12).setFill()
            NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5).fill()
        }
    }
}

/// 工具栏图标：SF Symbol，或自绘的字母（保证是大写，不依赖系统图标的样式）。
enum ToolbarIcon {
    case symbol(String, fallback: String)
    case glyph(String)
    case circledGlyph(String)
}

@MainActor
final class ToolbarIconButton: ToolbarControl {
    private let image: NSImage?
    private let fallback: String
    private let circled: Bool
    var normalTint: NSColor = .white

    init(icon: ToolbarIcon) {
        switch icon {
        case .symbol(let symbol, let fallback):
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config)
            self.fallback = fallback
            circled = false
        case .glyph(let text):
            image = nil
            fallback = text
            circled = false
        case .circledGlyph(let text):
            image = nil
            fallback = text
            circled = true
        }
        super.init(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        drawBackground()
        let tint = isEnabled ? (isSelected ? NSColor.white : normalTint) : NSColor(white: 1, alpha: 0.3)
        if let image {
            let tinted = NSImage(size: image.size, flipped: false) { rect in
                image.draw(in: rect)
                tint.set()
                rect.fill(using: .sourceAtop)
                return true
            }
            let s = image.size
            let r = NSRect(x: bounds.midX - s.width / 2, y: bounds.midY - s.height / 2, width: s.width, height: s.height)
            tinted.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        } else if circled {
            // 圆圈里一个字母，尺寸与 SF Symbol 图标视觉上一致
            let d: CGFloat = 17
            let ring = NSBezierPath(ovalIn: NSRect(x: bounds.midX - d / 2, y: bounds.midY - d / 2, width: d, height: d))
            ring.lineWidth = 1.5
            tint.setStroke()
            ring.stroke()
            drawCentered(fallback, font: NSFont.systemFont(ofSize: 10.5, weight: .bold), color: tint)
        } else {
            drawCentered(fallback, font: NSFont.systemFont(ofSize: 16, weight: .semibold), color: tint)
        }
    }

    private func drawCentered(_ text: String, font: NSFont, color: NSColor) {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let s = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: NSPoint(x: bounds.midX - s.width / 2, y: bounds.midY - s.height / 2), withAttributes: attrs)
    }
}

@MainActor
final class ColorSwatchButton: ToolbarControl {
    let color: RGBAColor

    init(color: RGBAColor) {
        self.color = color
        super.init(frame: NSRect(x: 0, y: 0, width: 22, height: 28))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: 22, height: 28) }

    override func draw(_ dirtyRect: NSRect) {
        let d: CGFloat = 14
        let r = NSRect(x: bounds.midX - d / 2, y: bounds.midY - d / 2, width: d, height: d)
        color.nsColor.setFill()
        NSBezierPath(ovalIn: r).fill()
        NSColor(white: 1, alpha: 0.35).setStroke()
        NSBezierPath(ovalIn: r.insetBy(dx: 0.5, dy: 0.5)).stroke()
        if isSelected {
            NSColor.white.setStroke()
            let ring = NSBezierPath(ovalIn: r.insetBy(dx: -3, dy: -3))
            ring.lineWidth = 2
            ring.stroke()
        }
    }
}

@MainActor
final class StrokeSizeButton: ToolbarControl {
    let size: StrokeSize

    init(size: StrokeSize) {
        self.size = size
        super.init(frame: NSRect(x: 0, y: 0, width: 24, height: 28))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: 24, height: 28) }

    override func draw(_ dirtyRect: NSRect) {
        drawBackground()
        let d: CGFloat = [4, 7, 10][size.rawValue]
        NSColor.white.setFill()
        NSBezierPath(ovalIn: NSRect(x: bounds.midX - d / 2, y: bounds.midY - d / 2, width: d, height: d)).fill()
    }
}
