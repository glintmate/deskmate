import AppKit
import SoketCore

/// 快捷键录制控件：点击后按下组合键即可。Esc 取消。
@MainActor
final class ShortcutRecorderView: NSView {
    var combo: HotkeyCombo { didSet { needsDisplay = true } }
    var onRecord: ((HotkeyCombo) -> Void)?
    var onRecordingChanged: ((Bool) -> Void)?

    private(set) var isRecording = false {
        didSet {
            needsDisplay = true
            if oldValue != isRecording { onRecordingChanged?(isRecording) }
        }
    }
    private var liveModifiers: String = ""

    init(combo: HotkeyCombo) {
        self.combo = combo
        super.init(frame: NSRect(x: 0, y: 0, width: 160, height: 26))
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(.button)
        setAccessibilityLabel(L("快捷键录制"))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: 160, height: 26) }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if isRecording {
            stopRecording()
        } else {
            window?.makeFirstResponder(self)
            liveModifiers = ""
            isRecording = true
        }
    }

    func stopRecording() {
        liveModifiers = ""
        isRecording = false
    }

    override func resignFirstResponder() -> Bool {
        stopRecording()
        return super.resignFirstResponder()
    }

    override func flagsChanged(with event: NSEvent) {
        guard isRecording else { return super.flagsChanged(with: event) }
        let c = HotkeyCombo(keyCode: 0, cocoaModifierFlags: event.modifierFlags.rawValue)
        liveModifiers = c.modifierSymbols
        needsDisplay = true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isRecording, window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else { return super.keyDown(with: event) }
        let code = UInt32(event.keyCode)
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if code == KeyCodes.escape && flags.isEmpty {
            stopRecording()
            return
        }
        if KeyCodes.isModifierKey(code) { return }
        let newCombo = HotkeyCombo(keyCode: event.keyCode, cocoaModifierFlags: flags.rawValue)
        stopRecording()
        onRecord?(newCombo)
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        (isRecording ? NSColor.controlAccentColor.withAlphaComponent(0.15) : NSColor.controlBackgroundColor).setFill()
        path.fill()
        (isRecording ? NSColor.controlAccentColor : NSColor.separatorColor).setStroke()
        path.lineWidth = isRecording ? 1.5 : 1
        path.stroke()

        let text: String
        let color: NSColor
        if isRecording {
            text = liveModifiers.isEmpty ? L("请按下快捷键…") : liveModifiers + "…"
            color = .controlAccentColor
        } else {
            text = combo.displayString
            color = .labelColor
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: color,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2), withAttributes: attrs)
    }
}
