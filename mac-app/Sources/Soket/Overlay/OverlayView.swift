import AppKit
import SoketCore

/// 单个显示器上的遮罩视图。坐标 = 显示器本地点坐标（isFlipped，y 向下）。
@MainActor
final class OverlayView: NSView {
    enum Phase: Equatable {
        /// 选择中（悬停高亮窗口 / 拖拽矩形）
        case selecting
        /// 已有选区，可调整与标注
        case editing
        /// 其它显示器正在编辑，本屏只显示暗层
        case inactive
    }

    enum DragState {
        case none
        case pendingClick(start: CGPoint)
        case creatingSelection(start: CGPoint)
        case movingSelection(start: CGPoint, original: CGRect)
        case resizing(handle: ResizeHandle, original: CGRect)
        case drawing(start: CGPoint)
        case movingAnnotation(index: Int, start: CGPoint, original: Annotation, moved: Bool)
    }

    weak var controller: OverlayController?
    let capture: DisplayCapture
    /// 本屏内的窗口矩形（本地坐标，最上层在前）。
    let windowRects: [CGRect]
    let renderer: AnnotationRenderer
    lazy var loupe = LoupeRenderer(capture: capture)

    var phase: Phase = .selecting
    var hoverRect: CGRect?
    var pointer: CGPoint?
    var selection: CGRect = .zero
    var drag: DragState = .none

    // 编辑状态
    var history = AnnotationHistory()
    var tool: AnnotationTool?
    var color: RGBAColor = .red
    var strokeSize: StrokeSize = .medium
    var inProgress: Annotation?
    /// 拖动标注时的实时列表（mouseUp 时提交为一个撤销步骤）
    var liveItems: [Annotation]?
    var toolbar: EditorToolbar?
    var hintLabel: NSTextField?
    var textEditor: TextAnnotationEditor?
    /// 重新编辑已有文字时：被编辑标注在列表中的位置与原值
    var textEditTarget: (index: Int, original: Annotation)?

    var space: DisplaySpace { capture.space }

    static let accent = NSColor(srgbRed: 0.16, green: 0.56, blue: 1.0, alpha: 1)
    static let dimColor = CGColor(gray: 0, alpha: 0.42)

    init(frame: NSRect, capture: DisplayCapture, windowRects: [CGRect]) {
        self.capture = capture
        self.windowRects = windowRects
        self.renderer = AnnotationRenderer(capture: capture)
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect, .cursorUpdate],
            owner: self, userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    // MARK: - 状态切换

    func beginSelecting(pointer p: CGPoint?) {
        phase = .selecting
        if let p, bounds.contains(p) {
            pointer = p
            hoverRect = windowRect(at: p)
            NSCursor.crosshair.set()
        }
        needsDisplay = true
    }

    func enterEditing(selection rect: CGRect) {
        let clipped = rect.intersection(bounds)
        guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1 else { return }
        selection = space.snap(clipped)
        phase = .editing
        hoverRect = nil
        pointer = nil
        drag = .none
        controller?.viewEnteredEditing(self)
        window?.makeFirstResponder(self)
        showToolbar()
        needsDisplay = true
    }

    /// 右键：从编辑回到选择。
    func resetToSelecting() {
        discardTextEditor()
        removeToolbar()
        history.reset()
        tool = nil
        inProgress = nil
        liveItems = nil
        drag = .none
        selection = .zero
        hoverRect = nil
        phase = .selecting
        needsDisplay = true
    }

    func setInactive() {
        discardTextEditor()
        removeToolbar()
        phase = .inactive
        hoverRect = nil
        pointer = nil
        needsDisplay = true
    }

    func clearPointer() {
        guard pointer != nil || hoverRect != nil else { return }
        pointer = nil
        if phase == .selecting { hoverRect = nil }
        needsDisplay = true
    }

    func teardown() {
        discardTextEditor()
        removeToolbar()
        controller = nil
    }

    func windowRect(at p: CGPoint) -> CGRect {
        SelectionGeometry.topmostRect(containing: p, in: windowRects) ?? bounds
    }

    /// 当前（拖拽中的）选区矩形。
    var activeSelectionRect: CGRect? {
        switch phase {
        case .editing:
            return selection
        case .selecting:
            if case .creatingSelection = drag { return selection }
            return hoverRect
        case .inactive:
            return nil
        }
    }

    var displayedItems: [Annotation] {
        var items = liveItems ?? history.items
        if let target = textEditTarget, target.index < items.count, textEditor != nil {
            items.remove(at: target.index)
        }
        if let inProgress { items.append(inProgress) }
        return items
    }

    // MARK: - 绘制

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let hole = activeSelectionRect

        // 暗层（选区处挖空）
        ctx.saveGState()
        ctx.setFillColor(Self.dimColor)
        ctx.addRect(bounds)
        if let hole { ctx.addRect(hole) }
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()

        switch phase {
        case .inactive:
            return
        case .selecting:
            if let hole {
                let isDragging: Bool
                if case .creatingSelection = drag { isDragging = true } else { isDragging = false }
                strokeSelection(ctx, hole, width: isDragging ? 1.5 : 3)
                drawSizeLabel(for: hole)
            }
            if let pointer {
                loupe.draw(in: ctx, cursor: pointer, bounds: bounds, selectionSize: hole.map { space.pixelSize(ofLocal: $0) })
            }
        case .editing:
            ctx.saveGState()
            ctx.clip(to: selection)
            renderer.draw(displayedItems, in: ctx)
            ctx.restoreGState()
            strokeSelection(ctx, selection, width: 1.5)
            if isInteractingWithSelection == false {
                drawHandles(ctx)
            }
            drawSizeLabel(for: selection)
        }
    }

    var isInteractingWithSelection: Bool {
        switch drag {
        case .movingSelection, .resizing: return true
        default: return false
        }
    }

    private func strokeSelection(_ ctx: CGContext, _ r: CGRect, width: CGFloat) {
        ctx.saveGState()
        ctx.setStrokeColor(Self.accent.cgColor)
        ctx.setLineWidth(width)
        ctx.stroke(r.insetBy(dx: -width / 2, dy: -width / 2))
        ctx.restoreGState()
    }

    private func drawHandles(_ ctx: CGContext) {
        let size: CGFloat = 7
        ctx.saveGState()
        for h in ResizeHandle.allCases {
            let p = h.point(in: selection)
            let r = CGRect(x: p.x - size / 2, y: p.y - size / 2, width: size, height: size)
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fillEllipse(in: r)
            ctx.setStrokeColor(Self.accent.cgColor)
            ctx.setLineWidth(1.5)
            ctx.strokeEllipse(in: r)
        }
        ctx.restoreGState()
    }

    private func drawSizeLabel(for r: CGRect) {
        let px = space.pixelSize(ofLocal: r)
        let text = "\(px.width) × \(px.height)" as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let ts = text.size(withAttributes: attrs)
        let boxSize = CGSize(width: ts.width + 12, height: ts.height + 6)
        let frame = SelectionGeometry.sizeLabelFrame(size: boxSize, selection: r, bounds: bounds)
        NSColor(white: 0, alpha: 0.72).setFill()
        NSBezierPath(roundedRect: frame, xRadius: 4, yRadius: 4).fill()
        text.draw(at: CGPoint(x: frame.minX + 6, y: frame.minY + 3), withAttributes: attrs)
    }
}
