import AppKit
import SoketCore

extension OverlayView {
    // MARK: - 工具栏

    func showToolbar() {
        guard phase == .editing else { return }
        let bar: EditorToolbar
        if let toolbar {
            bar = toolbar
        } else {
            bar = EditorToolbar()
            bar.onCommand = { [weak self] cmd in self?.handleToolbar(cmd) }
            bar.onHover = { [weak self] text, sender in self?.showHint(text, for: sender) }
            addSubview(bar)
            toolbar = bar
        }
        bar.frame = SelectionGeometry.toolbarFrame(size: bar.frame.size, selection: selection, bounds: bounds)
        bar.isHidden = false
        refreshToolbar()
    }

    func hideToolbarDuringDrag() {
        toolbar?.isHidden = true
        showHint(nil, for: nil)
    }

    func removeToolbar() {
        toolbar?.removeFromSuperview()
        toolbar = nil
        showHint(nil, for: nil)
    }

    func refreshToolbar() {
        toolbar?.update(tool: tool, color: color, stroke: strokeSize, canUndo: history.canUndo, canRedo: history.canRedo)
    }

    func showHint(_ text: String?, for sender: NSView?) {
        guard let text, let sender, let toolbar, !toolbar.isHidden else {
            hintLabel?.isHidden = true
            return
        }
        let label: NSTextField
        if let hintLabel {
            label = hintLabel
        } else {
            label = NSTextField(labelWithString: "")
            label.font = .systemFont(ofSize: 11)
            label.textColor = .white
            label.drawsBackground = true
            label.backgroundColor = NSColor(white: 0, alpha: 0.85)
            label.isBezeled = false
            label.alignment = .center
            addSubview(label)
            hintLabel = label
        }
        label.stringValue = " \(text) "
        label.sizeToFit()
        let senderFrame = convert(sender.bounds, from: sender)
        var frame = CGRect(x: senderFrame.midX - label.frame.width / 2, y: toolbar.frame.maxY + 4,
                           width: label.frame.width, height: label.frame.height)
        if frame.maxY > bounds.maxY { frame.origin.y = toolbar.frame.minY - 4 - frame.height }
        frame.origin.x = min(max(frame.minX, 2), bounds.maxX - frame.width - 2)
        label.frame = frame
        label.isHidden = false
    }

    func handleToolbar(_ cmd: ToolbarCommand) {
        if textEditor != nil { commitText() }
        switch cmd {
        case .tool(let t):
            tool = (tool == t) ? nil : t
        case .color(let c):
            color = c
        case .stroke(let s):
            strokeSize = s
        case .undo:
            undo()
        case .redo:
            redo()
        case .save:
            controller?.output(.save, from: self)
            return
        case .copy, .done:
            controller?.output(.copy, from: self)
            return
        case .ocr:
            controller?.output(.ocr, from: self)
            return
        case .cancel:
            controller?.cancel()
            return
        }
        refreshToolbar()
        window?.makeFirstResponder(self)
    }

    func undo() {
        history.undo()
        refreshToolbar()
        needsDisplay = true
    }

    func redo() {
        history.redo()
        refreshToolbar()
        needsDisplay = true
    }

    // MARK: - 文字

    var isEditingText: Bool { textEditor != nil }

    func beginTextEditing(at p: CGPoint, existing: (index: Int, original: Annotation)?) {
        var origin = p
        var fontSize = strokeSize.fontSize
        var textColor = color
        var initial = ""
        if let existing, case .text(let s, let o, let f, _) = existing.original.shape {
            origin = o
            fontSize = f
            textColor = existing.original.color
            initial = s
            textEditTarget = existing
        } else {
            // 让光标位于文字行中间
            origin = CGPoint(x: p.x, y: p.y - fontSize * 0.6)
            textEditTarget = nil
        }
        let editor = TextAnnotationEditor(origin: origin, fontSize: fontSize, color: textColor,
                                          maxWidth: selection.maxX - origin.x, initialText: initial)
        editor.onCommit = { [weak self] in self?.commitText() }
        addSubview(editor)
        textEditor = editor
        window?.makeFirstResponder(editor)
        if !initial.isEmpty { editor.selectAll(nil) }
        needsDisplay = true
    }

    func commitText() {
        guard let editor = textEditor else { return }
        let text = editor.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : editor.string
        let size = editor.measuredSize()
        let origin = editor.frame.origin
        let target = textEditTarget

        textEditor = nil
        textEditTarget = nil
        editor.onCommit = nil
        editor.removeFromSuperview()
        window?.makeFirstResponder(self)

        var items = history.items
        var insertIndex = items.count
        if let target, target.index < items.count {
            items.remove(at: target.index)
            insertIndex = target.index
        }
        if !text.isEmpty {
            let a = Annotation(
                id: target?.original.id ?? UUID(),
                shape: .text(text, origin: origin, fontSize: editor.fontSize, size: size),
                color: editor.color,
                width: 0
            )
            items.insert(a, at: insertIndex)
        }
        history.commit(items)
        refreshToolbar()
        needsDisplay = true
    }

    func discardTextEditor() {
        guard let editor = textEditor else { return }
        textEditor = nil
        textEditTarget = nil
        editor.onCommit = nil
        editor.removeFromSuperview()
    }

    // MARK: - 输出

    func renderOutput() -> CGImage? {
        guard phase == .editing else { return nil }
        return ImageExporter.render(capture: capture, selection: selection, annotations: history.items, renderer: renderer)
    }
}
