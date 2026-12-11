import AppKit
import SoketCore

/// 翻译流程：
/// - 双击修饰键：有选中文字就翻译选中内容，否则翻译鼠标下的词
/// - 按住悬停键停在词上：翻译鼠标下的词（不抢键盘）
///
/// 识别语言 → 词典/读音（本机、即时）→ 系统翻译（稍后补上）。
@MainActor
final class TranslateCoordinator {
    private let tapMonitor = ModifierTapMonitor()
    private let hoverMonitor = HoverLookupMonitor()
    private let selectionGrabber: SelectedTextGrabber
    private let wordGrabber = WordAtPointGrabber()
    private let highlighter = WordHighlighter()
    private let translator = AppleTranslator()
    private lazy var popup: TranslatePopupController = {
        let p = TranslatePopupController(translator: translator)
        p.onClose = { [weak self] in self?.popupDidClose() }
        p.onScopeChange = { [weak self] scope in self?.switchScope(to: scope) }
        p.onSwitchEngine = { [weak self] in self?.switchEngine() }
        p.onTargetChange = { [weak self] code in self?.switchTarget(to: code) }
        p.onAsk = { [weak self] question in self?.ask(question) }
        p.onStopAnswer = { [weak self] in self?.stopAnswer() }
        p.onCompact = { [weak self] in self?.compactNow(focus: nil) }
        p.onOpenHistory = { [weak self] in
            self?.popup.close()
            ChatHistoryWindowController.shared.show()
        }
        return p
    }()
    private var task: Task<Void, Never>?
    private var settingsObserver: NSObjectProtocol?

    /// 当前弹窗是否由悬停打开，以及对应单词的位置。
    private var hoverWordRect: CGRect?
    private var isHoverPopup = false
    private var hoverCloseWork: DispatchWorkItem?
    /// 当前弹窗对应的取词结果（选中文字翻译时为 nil），用于切换 词/句/行。
    private var pointed: PointedWord?
    /// 当前弹窗这次翻译的参数，按 E 换引擎时原样重来。
    private var current: (text: String, wordRect: CGRect?, scope: LookupScope, engine: TranslateEngine, target: String)?
    /// 追问对话（跟着当前弹窗内容走，换了内容就清空）。
    private var chat: [ChatMessage] = []
    /// 当前追问的上下文压缩。
    private var chatCompaction: ChatCompaction?
    private var chatTask: Task<Void, Never>?
    /// 当前对话对应的历史记录（第一次追问时创建，每次回答完保存）。
    private var chatSession: ChatSession?
    /// 大模型结果缓存：同一个词反复悬停不重复请求。
    private var cache = TranslationCache()

    /// 最长翻译字数，避免误选整页内容。
    static let maxLength = 5000

    init(clipboard: ClipboardManager) {
        selectionGrabber = SelectedTextGrabber(clipboard: clipboard)
        wordGrabber.excludedWindowNumbers = { [weak self] in
            guard let self else { return [] }
            return [self.popup.isVisible ? self.popup.panel.windowNumber : nil, self.highlighter.windowNumber].compactMap { $0 }
        }
    }

    func start() {
        tapMonitor.onDoubleTap = { [weak self] in self?.lookup() }
        hoverMonitor.onDwell = { [weak self] p in self?.hoverLookup(at: p) }
        hoverMonitor.onMove = { [weak self] p, held in self?.hoverMoved(to: p, modifierHeld: held) }
        applySettings()
        settingsObserver = NotificationCenter.default.addObserver(
            forName: SettingsStore.translateSettingsDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applySettings() }
        }
    }

    private func applySettings() {
        let s = SettingsStore.shared
        if s.translateTrigger != tapMonitor.key { tapMonitor.start(key: s.translateTrigger) }
        if s.translateHoverModifier != hoverMonitor.modifier { hoverMonitor.start(modifier: s.translateHoverModifier) }
    }

    // MARK: - 双击触发

    /// 有选中文字就翻译选中内容，否则翻译鼠标下的词。
    func lookup() {
        let mouse = NSEvent.mouseLocation
        task?.cancel()
        task = Task { [weak self] in
            guard let self else { return }
            switch await self.selectionGrabber.grab() {
            case .success(let raw):
                let text = Self.normalize(raw)
                // 弹窗开着时对同一段文字再触发一次 = 关闭
                if self.popup.currentSource == text, !self.popup.isPinned {
                    self.popup.close()
                    return
                }
                await self.translate(text, anchor: .cursor(mouse), takeFocus: true, wordRect: nil)
            case .failure(.nothingSelected):
                guard let word = await self.wordGrabber.word(atAppKit: mouse), !Task.isCancelled else {
                    if !Task.isCancelled { HUDToast.shared.show(L("先选中文字，或把鼠标放在要查的词上")) }
                    return
                }
                if self.popup.currentSource == word.text, !self.popup.isPinned {
                    self.popup.close()
                    return
                }
                await self.translate(word.text, anchor: word.rect.map { .word($0) } ?? .cursor(mouse),
                                     takeFocus: true, wordRect: word.rect, pointed: word)
            case .failure(.noPermission):
                SystemPermission.requestAccessibility()
                HUDToast.shared.show(L("翻译需要「辅助功能」权限：系统设置 → 隐私与安全性 → 辅助功能"))
            case .failure(.secureInput):
                HUDToast.shared.show(L("当前处于安全输入状态（如密码框），无法取词"))
            }
        }
    }

    // MARK: - 悬停触发

    private func hoverLookup(at point: NSPoint) {
        // 鼠标在弹窗上时不取词（用户可能在选弹窗里的字）
        if popup.isVisible, popup.frame.contains(point) { return }
        task?.cancel()
        task = Task { [weak self] in
            guard let self, let word = await self.wordGrabber.word(atAppKit: point), !Task.isCancelled else { return }
            if self.popup.isVisible, self.popup.currentSource == word.text { return }
            if self.popup.isPinned { return }
            await self.translate(word.text, anchor: word.rect.map { .word($0) } ?? .cursor(point),
                                 takeFocus: false, wordRect: word.rect, fromHover: true, pointed: word)
        }
    }

    private func hoverMoved(to point: NSPoint, modifierHeld: Bool) {
        guard isHoverPopup, popup.isVisible, !popup.isPinned else { return }
        if HoverPolicy.shouldClose(mouse: point, wordRect: hoverWordRect, popupRect: popup.frame, modifierHeld: modifierHeld) {
            guard hoverCloseWork == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.hoverCloseWork = nil
                    // 宽限期过后再确认一次：鼠标可能已经回到单词或弹窗上
                    let now = NSEvent.mouseLocation
                    let held = self.hoverMonitor.modifier.isExclusivelyHeld(cocoaFlags: NSEvent.modifierFlags.rawValue)
                    if self.isHoverPopup, !self.popup.isPinned,
                       HoverPolicy.shouldClose(mouse: now, wordRect: self.hoverWordRect, popupRect: self.popup.frame, modifierHeld: held) {
                        self.popup.close()
                    }
                }
            }
            hoverCloseWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + HoverPolicy.closeGrace, execute: work)
        } else {
            hoverCloseWork?.cancel()
            hoverCloseWork = nil
        }
    }

    private func popupDidClose() {
        highlighter.hide()
        isHoverPopup = false
        hoverWordRect = nil
        hoverCloseWork?.cancel()
        hoverCloseWork = nil
        pointed = nil
        current = nil
        resetChat()
    }

    private func resetChat() {
        chatTask?.cancel()
        chatTask = nil
        chat = []
        chatCompaction = nil
        chatSession = nil
    }

    /// 把当前对话写进历史（设置里关掉时不保存）。
    private func saveChat(translation: String?, model: String) {
        guard let current else { return }
        var session = chatSession ?? ChatSession(selection: current.text, translation: translation,
                                                 sourceLanguage: popup.currentSourceLanguage ?? "", targetLanguage: current.target,
                                                 model: model)
        session.messages = chat
        session.compaction = chatCompaction
        if session.translation == nil { session.translation = translation }
        chatSession = session
        ChatHistory.shared.save(session)
    }

    /// 换另一个引擎重新翻译当前内容（弹窗原地更新）。
    private func switchEngine() {
        guard let current, popup.isVisible else { return }
        let fromHover = isHoverPopup
        let pointed = self.pointed
        task?.cancel()
        task = Task { [weak self] in
            await self?.translate(current.text, anchor: .cursor(NSEvent.mouseLocation), takeFocus: false,
                                  wordRect: current.wordRect, fromHover: fromHover, pointed: pointed,
                                  scope: current.scope, inPlace: true, engine: current.engine.other, target: current.target)
        }
    }

    /// 换一种译文语言重新翻译（弹窗原地更新）。
    private func switchTarget(to code: String) {
        guard let current, popup.isVisible else { return }
        let fromHover = isHoverPopup
        let pointed = self.pointed
        task?.cancel()
        task = Task { [weak self] in
            await self?.translate(current.text, anchor: .cursor(NSEvent.mouseLocation), takeFocus: false,
                                  wordRect: current.wordRect, fromHover: fromHover, pointed: pointed,
                                  scope: current.scope, inPlace: true, engine: current.engine, target: code)
        }
    }

    // MARK: - 追问

    /// 就当前弹窗内容向大模型追问。回答语言固定为设置里的第一种语言（用户的母语）。
    private func ask(_ question: String) {
        guard let current, popup.isVisible, LLMTranslator.isConfigured else { return }
        let settings = SettingsStore.shared
        let baseURL = settings.translateLLMBaseURL
        let model = settings.translateLLMModel
        let answerLanguage = settings.translateTargets.first ?? current.target
        let thinking = settings.chatThinking
        let context = current.scope == .word ? pointed?.spans[.sentence]?.text : nil
        let translation = popup.currentTranslation
        let question = String(question.prefix(LLMChat.maxQuestionLength))
        if let focus = ChatCompactor.command(in: question) {
            compactNow(focus: focus.isEmpty ? nil : focus)
            return
        }

        chatTask?.cancel()
        // 上一个回答被停掉、还是空的：连同它的问题一起去掉
        if chat.last?.role == .user { chat.removeLast() }
        chat.append(ChatMessage(role: .user, text: question))
        popup.updateChat(chat, isAnswering: true, error: nil, compaction: chatCompaction)
        let sourceText = current.text

        chatTask = Task { [weak self] in
            guard let self else { return }
            // 对话超过自动压缩线：先压缩较早的内容再提问（压缩失败就照常提问）
            let earlier = Array(self.chat.dropLast())
            if ChatCompactor.level(history: earlier, compaction: self.chatCompaction) == .auto {
                self.popup.updateChat(self.chat, isAnswering: true, error: nil, compaction: self.chatCompaction,
                                      status: L("正在压缩上下文…"))
                if let c = try? await ChatCompactionService.compact(selection: sourceText, history: earlier,
                                                                    previous: self.chatCompaction, focus: nil) {
                    guard !Task.isCancelled, self.current?.text == sourceText else { return }
                    self.chatCompaction = c
                }
                guard !Task.isCancelled, self.current?.text == sourceText else { return }
                self.popup.updateChat(self.chat, isAnswering: true, error: nil, compaction: self.chatCompaction)
            }
            let messages = LLMChat.messages(answerLanguage: answerLanguage, selection: sourceText, context: context,
                                            translation: translation, history: self.chat, compaction: self.chatCompaction)
            var reply = ChatReply()
            do {
                reply = try await LLMTranslator.shared.chat(baseURL: baseURL, model: model, messages: messages, thinking: thinking) { [weak self] partial in
                    guard let self, !Task.isCancelled, self.current?.text == sourceText else { return }
                    let message = ChatMessage(role: .assistant, text: partial.answer, reasoning: partial.reasoning.isEmpty ? nil : partial.reasoning)
                    self.popup.updateChat(self.chat + [message], isAnswering: true, error: nil, compaction: self.chatCompaction)
                }
            } catch is CancellationError {
                return
            } catch let error as URLError where error.code == .cancelled {
                return
            } catch {
                guard self.current?.text == sourceText else { return }
                self.popup.updateChat(self.chat, isAnswering: false, error: L("回答失败：%@", error.localizedDescription),
                                      compaction: self.chatCompaction)
                return
            }
            guard !Task.isCancelled, self.current?.text == sourceText else { return }
            self.chat.append(ChatMessage(role: .assistant, text: reply.answer, reasoning: reply.reasoning.isEmpty ? nil : reply.reasoning))
            self.popup.updateChat(self.chat, isAnswering: false,
                                  error: reply.thinkingIgnored ? L("这个模型不支持切换思考模式，已按默认方式回答") : nil,
                                  compaction: self.chatCompaction)
            self.saveChat(translation: translation, model: model)
            self.makeTopicIfNeeded(language: answerLanguage, baseURL: baseURL, model: model)
        }
    }

    /// 压缩当前追问的上下文（弹窗里点「压缩上下文」或输入 /compact）。
    private func compactNow(focus: String?) {
        guard let current, popup.isVisible, LLMTranslator.isConfigured else { return }
        guard ChatCompactor.compactableCount(chat, chatCompaction) >= ChatCompactor.minimumToCompact else {
            popup.updateChat(chat, isAnswering: false, error: L("对话还很短，暂时不需要压缩"), compaction: chatCompaction)
            return
        }
        chatTask?.cancel()
        let sourceText = current.text
        let history = chat
        popup.updateChat(chat, isAnswering: true, error: nil, compaction: chatCompaction, status: L("正在压缩上下文…"))
        chatTask = Task { [weak self] in
            guard let self else { return }
            do {
                let c = try await ChatCompactionService.compact(selection: sourceText, history: history,
                                                                previous: self.chatCompaction, focus: focus)
                guard !Task.isCancelled, self.current?.text == sourceText else { return }
                if let c { self.chatCompaction = c }
                self.chatTask = nil
                self.popup.updateChat(self.chat, isAnswering: false, error: nil, compaction: self.chatCompaction)
                self.saveChat(translation: self.popup.currentTranslation, model: SettingsStore.shared.translateLLMModel)
            } catch {
                guard !Task.isCancelled, self.current?.text == sourceText else { return }
                if (error as? URLError)?.code == .cancelled || error is CancellationError { return }
                self.chatTask = nil
                self.popup.updateChat(self.chat, isAnswering: false, error: L("压缩失败：%@", error.localizedDescription),
                                      compaction: self.chatCompaction)
            }
        }
    }

    /// 第一次回答完后，请模型把会话概括成一个短标题（历史列表用）。只做一次；失败就保留本地摘要标题。
    private func makeTopicIfNeeded(language: String, baseURL: String, model: String) {
        guard SettingsStore.shared.translateChatHistory, let session = chatSession, session.topic == nil,
              let question = session.messages.first(where: { $0.role == .user })?.text,
              let answer = session.messages.first(where: { $0.role == .assistant })?.text else { return }
        let id = session.id
        chatSession?.topic = ""  // 标记已在生成，避免第二个问题再发一次
        let messages = ChatTitle.messages(language: language, selection: session.selection, question: question, answer: answer)
        Task { [weak self] in
            guard let raw = try? await LLMTranslator.shared.chat(baseURL: baseURL, model: model, messages: messages,
                                                                  thinking: .off, onPartial: { _ in }).answer,
                  let topic = ChatTitle.clean(raw) else { return }
            ChatHistory.shared.setTopic(topic, id: id)
            if self?.chatSession?.id == id { self?.chatSession?.topic = topic }
        }
    }

    /// 停止生成：保留已经生成的部分。
    private func stopAnswer() {
        chatTask?.cancel()
        chatTask = nil
        if let partial = popup.currentChat.last, partial.role == .assistant, chat.last?.role == .user {
            chat.append(ChatMessage(role: .assistant, text: partial.text + " …", reasoning: partial.reasoning))
            saveChat(translation: popup.currentTranslation, model: SettingsStore.shared.translateLLMModel)
        }
        popup.updateChat(chat, isAnswering: false, error: nil, compaction: chatCompaction)
    }

    /// 切换取词范围：弹窗原地更新，高亮框换成新范围。
    private func switchScope(to scope: LookupScope) {
        guard let pointed, let span = pointed.spans[scope], popup.isVisible else { return }
        let fromHover = isHoverPopup
        task?.cancel()
        task = Task { [weak self] in
            await self?.translate(span.text, anchor: .cursor(NSEvent.mouseLocation), takeFocus: false,
                                  wordRect: span.rect, fromHover: fromHover, pointed: pointed, scope: scope, inPlace: true)
        }
    }

    // MARK: - 翻译

    /// - Parameters:
    ///   - pointed: 鼠标取词的结果（选中文字时为 nil），弹窗据此显示 词/句/行 切换
    ///   - inPlace: 切换范围时为 true：不重新摆放弹窗，原地更新内容
    private func translate(_ text: String, anchor: TranslatePopupController.Anchor, takeFocus: Bool,
                           wordRect: CGRect?, fromHover: Bool = false, pointed: PointedWord? = nil,
                           scope: LookupScope = .word, inPlace: Bool = false, engine: TranslateEngine? = nil,
                           target: String? = nil) async {
        let settings = SettingsStore.shared
        let targets = settings.translateTargets
        let choice: TargetPicker.Choice
        if let forced = target, targets.contains(forced) || TranslateLanguage.all.contains(where: { $0.code == forced }) {
            // 弹窗里手动选了译文语言
            let source = TargetPicker.choose(text: text, targets: [forced]).source
            choice = .init(source: source, target: forced, alreadyInTarget: TranslateLanguage.base(source) == TranslateLanguage.base(forced))
        } else {
            choice = TargetPicker.choose(text: text, targets: targets)
        }
        let source = choice.source
        let target = choice.target
        let kind = TextKind.classify(text, language: source)

        // 代码标识符按拆开后的词组翻译：getUserName → get user name
        let humanized = kind == .word ? TermTokenizer.humanize(text) : text
        var state = TranslatePopupState(
            source: text, sourceLanguage: source, targetLanguage: target, kind: kind,
            englishAccent: settings.translateEnglishAccent
        )
        state.scopes = pointed?.availableScopes ?? []
        state.scope = scope
        let llmReady = LLMTranslator.isConfigured
        var chosen = engine ?? settings.translateEngine
        if chosen == .llm, !llmReady {
            chosen = .apple
            state.engineNotice = L("大模型未设置")
        }
        state.engine = chosen
        state.canSwitchEngine = llmReady
        state.targets = targets.contains(target) ? targets : targets + [target]
        state.canAsk = llmReady
        if llmReady {
            state.suggestions = LLMChat.suggestions(for: text, kind: kind, language: targets.first ?? target)
        }
        // 换了内容（不只是换语言/引擎）就开始新的对话
        let sameContent = inPlace && current?.text == text
        if !sameContent { resetChat() }
        state.chat = chat
        if kind != .sentence {
            state.dictionary = DictionaryLookup.lookup(text)
            switch TranslateLanguage.base(source) {
            case "zh": state.reading = Romanization.pinyin(text)
            case "ja": state.reading = Romanization.japaneseReading(text)
            default: if humanized != text { state.reading = humanized }
            }
        }

        if inPlace, popup.isVisible {
            popup.update(state)
        } else {
            if popup.isVisible { popup.close() }
            popup.show(state, anchor: anchor, takeFocus: takeFocus)
        }
        self.pointed = pointed
        current = (text, wordRect, scope, chosen, target)
        isHoverPopup = fromHover
        hoverWordRect = wordRect
        if let wordRect { highlighter.show(wordRect) } else { highlighter.hide() }

        if kind == .word, settings.translateAutoSpeak, !inPlace {
            let lang = TranslateLanguage.base(source) == "en" ? state.englishAccent : source
            SpeechPlayer.shared.speak(text, language: lang, slow: true)
        }

        if choice.alreadyInTarget {
            state.error = L("原文已经是%@。可在上方切换译文语言，或在设置 → 翻译里添加第二种语言", TranslateLanguage.shortName(target))
        } else if chosen == .llm {
            // 查单词时把所在句子当上下文，帮模型选对词义
            let context = scope == .word ? pointed?.spans[.sentence]?.text : nil
            await translateWithLLM(text, source: source, target: target, kind: kind, context: context, state: &state)
            return
        } else {
            do {
                state.translation = try await translator.translate(humanized, from: source, to: target)
            } catch is CancellationError {
                return
            } catch {
                if settings.translateLLMFallback, llmReady, !Task.isCancelled {
                    state.engine = .llm
                    state.engineNotice = L("系统翻译不可用")
                    current?.engine = .llm
                    let context = scope == .word ? pointed?.spans[.sentence]?.text : nil
                    await translateWithLLM(text, source: source, target: target, kind: kind, context: context, state: &state)
                    return
                }
                state.error = L("翻译失败：%@", error.localizedDescription)
            }
        }
        guard !Task.isCancelled, popup.currentSource == text else { return }
        popup.update(state)
    }

    /// 用大模型翻译：先查缓存，否则流式请求，边收边更新弹窗。
    private func translateWithLLM(_ text: String, source: String, target: String, kind: TextKind,
                                     context: String?, state: inout TranslatePopupState) async {
        let settings = SettingsStore.shared
        let model = settings.translateLLMModel.trimmingCharacters(in: .whitespaces)
        let baseURL = settings.translateLLMBaseURL
        state.engine = .llm
        state.model = model
        let key = TranslationCache.Key(engine: "llm:\(baseURL)|\(model)", text: text, target: target, context: context)
        if let hit = cache.get(key) {
            state.translation = hit.translation
            state.note = hit.note
            if popup.currentSource == text { popup.update(state) }
            return
        }

        let glossary = Glossary.matches(in: [text, context ?? ""].joined(separator: "\n"),
                                        entries: Glossary.parse(settings.translateGlossary))
        let message = LLMTranslate.userMessage(text: text, sourceLanguage: source, targetLanguage: target,
                                               kind: kind, context: context, glossary: glossary)
        state.isStreaming = true
        if popup.currentSource == text { popup.update(state) }

        var streaming = state
        do {
            let output = try await LLMTranslator.shared.translate(baseURL: baseURL, model: model, userMessage: message) { [weak self] partial in
                guard let self, !Task.isCancelled, self.popup.currentSource == text else { return }
                let parts = LLMTranslate.split(partial)
                streaming.translation = parts.translation.isEmpty ? nil : parts.translation
                streaming.note = parts.note
                if streaming.translation != nil { self.popup.update(streaming) }
            }
            let parts = LLMTranslate.split(output)
            state.translation = parts.translation
            state.note = parts.note
            if !parts.translation.isEmpty {
                cache.set(key, .init(translation: parts.translation, note: parts.note))
            }
        } catch is CancellationError {
            return
        } catch let error as URLError where error.code == .cancelled {
            return
        } catch {
            state.translation = nil
            state.note = nil
            state.error = L("大模型翻译失败：%@", error.localizedDescription)
        }
        state.isStreaming = false
        guard !Task.isCancelled, popup.currentSource == text else { return }
        popup.update(state)
    }

    /// 去掉首尾空白；PDF 等复制出来的单个换行换成空格，保留空行分段。
    static func normalize(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        text = text.replacingOccurrences(of: "\r\n", with: "\n")
        text = text.replacingOccurrences(of: #"(?<!\n)\n(?!\n)"#, with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
        if text.count > maxLength { text = String(text.prefix(maxLength)) }
        return text
    }
}
