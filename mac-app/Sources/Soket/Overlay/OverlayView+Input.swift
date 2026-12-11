import AppKit
import SoketCore

extension OverlayView {
    func localPoint(_ event: NSEvent) -> CGPoint {
        convert(event.locationInWindow, from: nil)
    }

    // MARK: - 鼠标移动

    override func mouseMoved(with event: NSEvent) {
        let p = localPoint(event)
        controller?.pointerMoved(in: self)
        switch phase {
        case .selecting:
            pointer = p
            hoverRect = windowRect(at: p)
            NSCursor.crosshair.set()
            needsDisplay = true
        case .editing:
            updateEditingCursor(at: p)
        case .inactive:
            NSCursor.arrow.set()
        }
    }

    override func cursorUpdate(with event: NSEvent) {
        mouseMoved(with: event)
    }

    override func mouseEntered(with event: NSEvent) {
        mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        if phase == .selecting, case .none = drag {
            clearPointer()
        }
    }

    func updateEditingCursor(at p: CGPoint) {
        if let toolbar, toolbar.frame.contains(p) {
            NSCursor.arrow.set()
        } else if let h = SelectionGeometry.handle(at: p, in: selection) {
            cursor(for: h).set()
        } else if let tool, selection.contains(p) {
            if history.topmostIndex(at: p, tool: tool) != nil {
                NSCursor.openHand.set()
            } else {
                (tool == .text ? NSCursor.iBeam : NSCursor.crosshair).set()
            }
        } else if selection.contains(p) {
            NSCursor.openHand.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    private func cursor(for h: ResizeHandle) -> NSCursor {
        switch h {
        case .left, .right: return .resizeLeftRight
        case .top, .bottom: return .resizeUpDown
        default: return .crosshair
        }
    }

    // MARK: - 按下

    override func mouseDown(with event: NSEvent) {
        let p = localPoint(event)
        controller?.makeKey(self)
        if window?.firstResponder !== self && textEditor == nil {
            window?.makeFirstResponder(self)
        }

        // 点击文字框以外的地方：先提交文字
        if textEditor != nil {
            commitText()
            return
        }

        switch phase {
        case .inactive:
            return
        case .selecting:
            drag = .pendingClick(start: p)
        case .editing:
            mouseDownEditing(at: p, event: event)
        }
    }

    private func mouseDownEditing(at p: CGPoint, event: NSEvent) {
        if let h = SelectionGeometry.handle(at: p, in: selection) {
            drag = .resizing(handle: h, original: selection)
            hideToolbarDuringDrag()
            return
        }
        guard selection.contains(p) else { return }

        if let tool {
            if let idx = history.topmostIndex(at: p, tool: tool) {
                drag = .movingAnnotation(index: idx, start: p, original: history.items[idx], moved: false)
                liveItems = history.items
                NSCursor.closedHand.set()
                return
            }
            let width = tool == .mosaic ? strokeSize.mosaicBrush : strokeSize.lineWidth
            switch tool {
            case .rectangle:
                inProgress = Annotation(shape: .rectangle(CGRect(origin: p, size: .zero)), color: color, width: width)
                drag = .drawing(start: p)
            case .ellipse:
                inProgress = Annotation(shape: .ellipse(CGRect(origin: p, size: .zero)), color: color, width: width)
                drag = .drawing(start: p)
            case .arrow:
                inProgress = Annotation(shape: .arrow(from: p, to: p), color: color, width: width)
                drag = .drawing(start: p)
            case .pen:
                inProgress = Annotation(shape: .pen([p]), color: color, width: width)
                drag = .drawing(start: p)
            case .mosaic:
                inProgress = Annotation(shape: .mosaic([p]), color: color, width: width)
                drag = .drawing(start: p)
            case .number:
                let d = strokeSize.numberDiameter
                history.append(Annotation(shape: .number(history.nextNumber, center: p, diameter: d), color: color, width: 0))
                refreshToolbar()
            case .text:
                beginTextEditing(at: p, existing: nil)
            }
            needsDisplay = true
            return
        }

        if event.clickCount == 2 {
            controller?.output(.copy, from: self)
            return
        }
        drag = .movingSelection(start: p, original: selection)
        hideToolbarDuringDrag()
        NSCursor.closedHand.set()
    }

    // MARK: - 拖动

    override func mouseDragged(with event: NSEvent) {
        let raw = localPoint(event)
        let p = SelectionGeometry.clamp(raw, to: bounds)
        switch drag {
        case .none:
            return
        case .pendingClick(let start):
            guard hypot(p.x - start.x, p.y - start.y) > 3 else { return }
            drag = .creatingSelection(start: start)
            fallthrough
        case .creatingSelection:
            if case .creatingSelection(let start) = drag {
                selection = space.snap(SelectionGeometry.rect(from: start, to: p))
                pointer = p
            }
        case .movingSelection(let start, let original):
            selection = space.snap(SelectionGeometry.move(original, by: CGSize(width: p.x - start.x, height: p.y - start.y), within: bounds))
        case .resizing(let handle, let original):
            selection = space.snap(SelectionGeometry.resize(original, handle: handle, to: p, within: bounds))
        case .drawing(let start):
            updateInProgress(start: start, to: p, shift: event.modifierFlags.contains(.shift))
        case .movingAnnotation(let index, let start, let original, _):
            var items = history.items
            guard index < items.count else { return }
            items[index] = original.offsetBy(dx: p.x - start.x, dy: p.y - start.y)
            liveItems = items
            drag = .movingAnnotation(index: index, start: start, original: original, moved: true)
        }
        needsDisplay = true
    }

    private func updateInProgress(start: CGPoint, to p: CGPoint, shift: Bool) {
        guard var a = inProgress else { return }
        switch a.shape {
        case .rectangle, .ellipse:
            var end = p
            if shift {
                let side = max(abs(p.x - start.x), abs(p.y - start.y))
                end = CGPoint(x: start.x + (p.x >= start.x ? side : -side), y: start.y + (p.y >= start.y ? side : -side))
            }
            let r = SelectionGeometry.rect(from: start, to: end)
            if case .rectangle = a.shape { a.shape = .rectangle(r) } else { a.shape = .ellipse(r) }
        case .arrow(let from, _):
            a.shape = .arrow(from: from, to: p)
        case .pen(var pts):
            if let last = pts.last, hypot(last.x - p.x, last.y - p.y) >= 1 { pts.append(p) }
            a.shape = .pen(pts)
        case .mosaic(var pts):
            if let last = pts.last, hypot(last.x - p.x, last.y - p.y) >= 1 { pts.append(p) }
            a.shape = .mosaic(pts)
        default:
            break
        }
        inProgress = a
    }

    // MARK: - 松开

    override func mouseUp(with event: NSEvent) {
        let p = SelectionGeometry.clamp(localPoint(event), to: bounds)
        let state = drag
        drag = .none
        switch state {
        case .none:
            break
        case .pendingClick:
            // 单击：选中光标下的窗口（没有窗口则为整个显示器）
            enterEditing(selection: hoverRect ?? windowRect(at: p))
        case .creatingSelection:
            if selection.width >= 2 && selection.height >= 2 {
                enterEditing(selection: selection)
            } else {
                selection = .zero
                hoverRect = windowRect(at: p)
            }
        case .movingSelection, .resizing:
            if selection.width < 1 || selection.height < 1, case .resizing(_, let original) = state {
                selection = original
            }
            showToolbar()
            updateEditingCursor(at: p)
        case .drawing:
            finishInProgress()
        case .movingAnnotation(let index, _, let original, let moved):
            if moved, let items = liveItems {
                history.commit(items)
            } else if tool == .text, case .text = original.shape {
                // 单击已有文字 → 重新编辑
                liveItems = nil
                beginTextEditing(at: p, existing: (index, original))
            }
            liveItems = nil
            refreshToolbar()
        }
        needsDisplay = true
    }

    private func finishInProgress() {
        guard let a = inProgress else { return }
        inProgress = nil
        var keep = true
        switch a.shape {
        case .rectangle(let r), .ellipse(let r):
            keep = r.width >= 2 || r.height >= 2
        case .arrow(let from, let to):
            keep = hypot(to.x - from.x, to.y - from.y) >= 4
        default:
            break
        }
        if keep {
            history.append(a)
            refreshToolbar()
        }
    }

    // MARK: - 右键

    override func rightMouseDown(with event: NSEvent) {
        switch phase {
        case .selecting, .inactive:
            if controller?.editingView == nil {
                controller?.cancel()
            } else {
                controller?.resetAllToSelecting()
            }
        case .editing:
            resetToSelecting()
            controller?.resetAllToSelecting()
            let p = localPoint(event)
            beginSelecting(pointer: p)
        }
    }

    // MARK: - 键盘

    override func keyDown(with event: NSEvent) {
        if controller?.handleKeyDown(event) != true {
            super.keyDown(with: event)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        controller?.cancel()
    }

    /// 编辑状态下的按键（由控制器转发）。
    func handleEditingKey(_ event: NSEvent) -> Bool {
        guard phase == .editing, textEditor == nil else { return false }
        let code = UInt32(event.keyCode)
        let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
        var delta: CGSize?
        switch code {
        case KeyCodes.leftArrow: delta = CGSize(width: -step, height: 0)
        case KeyCodes.rightArrow: delta = CGSize(width: step, height: 0)
        case KeyCodes.upArrow: delta = CGSize(width: 0, height: -step)
        case KeyCodes.downArrow: delta = CGSize(width: 0, height: step)
        case KeyCodes.returnKey, KeyCodes.keypadEnter:
            controller?.output(.copy, from: self)
            return true
        default:
            return false
        }
        if let delta {
            // 以像素为单位微调（Retina 下 1 像素 = 0.5 点）
            let d = CGSize(width: delta.width / space.pixelScale, height: delta.height / space.pixelScale)
            selection = space.snap(SelectionGeometry.move(selection, by: d, within: bounds))
            showToolbar()
            needsDisplay = true
        }
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard textEditor == nil, phase == .editing, event.modifierFlags.contains(.command) else {
            return super.performKeyEquivalent(with: event)
        }
        let code = UInt32(event.keyCode)
        let shift = event.modifierFlags.contains(.shift)
        switch code {
        case KeyCodes.z:
            if shift { redo() } else { undo() }
            return true
        case KeyCodes.c:
            controller?.output(.copy, from: self)
            return true
        case KeyCodes.returnKey, KeyCodes.keypadEnter:
            controller?.output(.copy, from: self)
            return true
        case KeyCodes.s:
            controller?.output(.save, from: self)
            return true
        default:
            return super.performKeyEquivalent(with: event)
        }
    }
}
