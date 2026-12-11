import AppKit
import SoketCore

/// 截图"转文字"：本机 Vision 识别选区文字，结果可编辑后复制。
@MainActor
final class TextRecognitionController: NSObject, NSWindowDelegate {
    var onClose: (() -> Void)?

    private let image: CGImage
    private var panel: NSPanel!
    private let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 440, height: 260))
    private let statusLabel = NSTextField(labelWithString: L("正在识别文字…"))
    private let spinner = NSProgressIndicator()
    private let copyButton = NSButton(title: L("复制"), target: nil, action: nil)
    private let closeButton = NSButton(title: L("关闭"), target: nil, action: nil)
    private var closed = false

    init(image: CGImage) {
        self.image = image
        super.init()
        buildPanel()
    }

    func present() {
        NSApp.activate(ignoringOtherApps: true)
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        recognize()
    }

    private func buildPanel() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 360),
                        styleMask: [.titled, .closable, .resizable, .utilityWindow],
                        backing: .buffered, defer: false)
        panel.title = L("转文字")
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 320, height: 220)
        panel.delegate = self

        textView.isRichText = false
        textView.font = NSFont.systemFont(ofSize: 14)
        textView.isEditable = false
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.autoresizingMask = [.width]

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = textView
        scroll.translatesAutoresizingMaskIntoConstraints = false

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.font = NSFont.systemFont(ofSize: 12)

        copyButton.target = self
        copyButton.action = #selector(copyText)
        copyButton.keyEquivalent = "\r"
        copyButton.bezelStyle = .rounded
        copyButton.isEnabled = false
        closeButton.target = self
        closeButton.action = #selector(closePanel)
        closeButton.keyEquivalent = "\u{1b}"
        closeButton.bezelStyle = .rounded

        let status = NSStackView(views: [spinner, statusLabel])
        status.spacing = 6
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let bottom = NSStackView(views: [status, spacer, closeButton, copyButton])
        bottom.spacing = 8
        bottom.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(scroll)
        content.addSubview(bottom)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            bottom.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 12),
            bottom.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            bottom.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            bottom.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
        panel.contentView = content
    }

    private func recognize() {
        let image = self.image
        Task { [weak self] in
            // 识别在后台线程执行，结果回到主线程更新界面
            let result = await Task.detached(priority: .userInitiated) {
                Result { try ClipboardOCRService.recognizeText(in: image) }
            }.value
            self?.show(result)
        }
    }

    private func show(_ result: Result<String, Error>) {
        guard !closed else { return }
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        switch result {
        case .success(let text) where !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            textView.string = text
            textView.isEditable = true
            copyButton.isEnabled = true
            statusLabel.stringValue = L("识别完成，可以直接修改后复制")
            panel.makeFirstResponder(textView)
            textView.setSelectedRange(NSRange(location: 0, length: 0))
        case .success:
            statusLabel.stringValue = L("没有识别到文字")
        case .failure(let error):
            statusLabel.stringValue = L("识别失败：%@", error.localizedDescription)
        }
    }

    @objc private func copyText() {
        let text = textView.string
        guard !text.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        HUDToast.shared.show(L("已复制识别的文字"))
        closePanel()
    }

    @objc private func closePanel() {
        panel.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard !closed else { return }
        closed = true
        onClose?()
    }
}
