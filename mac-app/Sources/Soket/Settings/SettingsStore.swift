import Foundation
import SoketCore

@MainActor
final class SettingsStore {
    static let shared = SettingsStore()
    static let didChange = Notification.Name("SoketHotkeysDidChange")

    private let defaults = UserDefaults.standard
    private let key = "hotkeys.v1"
    private var cache: [HotkeyAction: HotkeyCombo]

    private init() {
        cache = [:]
        if let data = defaults.data(forKey: key),
           let stored = try? JSONDecoder().decode([String: HotkeyCombo].self, from: data) {
            for (k, v) in stored {
                if let action = HotkeyAction(rawValue: k) { cache[action] = v }
            }
        }
    }

    func combo(for action: HotkeyAction) -> HotkeyCombo {
        cache[action] ?? action.defaultCombo
    }

    var allCombos: [HotkeyAction: HotkeyCombo] {
        Dictionary(uniqueKeysWithValues: HotkeyAction.allCases.map { ($0, combo(for: $0)) })
    }

    func setCombo(_ combo: HotkeyCombo, for action: HotkeyAction) {
        cache[action] = combo
        persist()
    }

    func resetDefaults() {
        cache = [:]
        defaults.removeObject(forKey: key)
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    // MARK: - 剪贴板

    static let clipboardSettingsDidChange = Notification.Name("SoketClipboardSettingsDidChange")
    private let retentionKey = "clipboard.retention.v1"
    private let ocrKey = "clipboard.ocrEnabled"

    var clipboardRetention: ClipboardRetention {
        get {
            guard let data = defaults.data(forKey: retentionKey),
                  let value = try? JSONDecoder().decode(ClipboardRetention.self, from: data) else { return .default }
            return value
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) { defaults.set(data, forKey: retentionKey) }
            NotificationCenter.default.post(name: Self.clipboardSettingsDidChange, object: nil)
        }
    }

    /// 图片文字识别，默认开启。
    var clipboardOCREnabled: Bool {
        get { defaults.object(forKey: ocrKey) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: ocrKey)
            NotificationCenter.default.post(name: Self.clipboardSettingsDidChange, object: nil)
        }
    }

    // MARK: - 翻译

    static let translateSettingsDidChange = Notification.Name("SoketTranslateSettingsDidChange")

    /// 触发翻译的修饰键，默认连按两次左 Control。
    var translateTrigger: TapModifierKey {
        get { defaults.string(forKey: "translate.trigger").flatMap(TapModifierKey.init(rawValue:)) ?? .default }
        set { setTranslate(newValue.rawValue, forKey: "translate.trigger") }
    }

    /// 悬停取词的修饰键，默认按住 ⌥。
    var translateHoverModifier: HoverModifier {
        get { defaults.string(forKey: "translate.hover").flatMap(HoverModifier.init(rawValue:)) ?? .default }
        set { setTranslate(newValue.rawValue, forKey: "translate.hover") }
    }

    /// 系统首选语言对应的默认译文语言。
    var systemTargetLanguage: String {
        TranslateLanguage.defaultTarget(preferredLanguages: Locale.preferredLanguages)
    }

    /// "翻译成"的 1–3 种语言（BCP-47），第一种为主。
    /// 没设置过时：系统语言 + 英文（系统语言是英文时 + 简体中文），兼容旧版的"目标语言/第二语言"。
    var translateTargets: [String] {
        get {
            if let list = defaults.stringArray(forKey: "translate.targets") {
                return TranslateLanguage.normalizedTargets(list, fallback: systemTargetLanguage)
            }
            let main = defaults.string(forKey: "translate.target") ?? systemTargetLanguage
            let second = defaults.string(forKey: "translate.secondary")
                ?? (TranslateLanguage.base(main) == "en" ? "zh-Hans" : "en")
            return TranslateLanguage.normalizedTargets([main, second], fallback: systemTargetLanguage)
        }
        set {
            setTranslate(TranslateLanguage.normalizedTargets(newValue, fallback: systemTargetLanguage), forKey: "translate.targets")
        }
    }

    /// 英文单词默认用哪种口音朗读："en-US" 或 "en-GB"。
    var translateEnglishAccent: String {
        get { defaults.string(forKey: "translate.accent") ?? "en-US" }
        set { setTranslate(newValue, forKey: "translate.accent") }
    }

    /// 查到单词时自动朗读一次。
    var translateAutoSpeak: Bool {
        get { defaults.bool(forKey: "translate.autoSpeak") }
        set { setTranslate(newValue, forKey: "translate.autoSpeak") }
    }

    /// 默认翻译引擎。
    var translateEngine: TranslateEngine {
        get { defaults.string(forKey: "translate.engine").flatMap(TranslateEngine.init(rawValue:)) ?? .apple }
        set { setTranslate(newValue.rawValue, forKey: "translate.engine") }
    }

    /// 大模型接口地址（OpenAI 兼容，如 https://api.openai.com/v1）。
    var translateLLMBaseURL: String {
        get { defaults.string(forKey: "translate.llmBaseURL") ?? "" }
        set { setTranslate(newValue, forKey: "translate.llmBaseURL") }
    }

    /// 大模型的模型名（由用户填写，例如 gpt-4o-mini、deepseek-chat、qwen2.5:7b）。
    var translateLLMModel: String {
        get { defaults.string(forKey: "translate.llmModel") ?? "" }
        set { setTranslate(newValue, forKey: "translate.llmModel") }
    }

    /// 系统翻译失败（语言包没装、不支持的语言对）时自动改用大模型。
    /// 把追问对话保存到本机，可在"追问历史"里查看。
    var translateChatHistory: Bool {
        get { defaults.object(forKey: "translate.chatHistory") as? Bool ?? true }
        set { setTranslate(newValue, forKey: "translate.chatHistory") }
    }

    /// 追问时的思考模式（自动 / 开 / 关），在追问输入框下面切换。
    static let chatThinkingDidChange = Notification.Name("SettingsStore.chatThinkingDidChange")
    var chatThinking: LLMThinking {
        get { defaults.string(forKey: "chat.thinking").flatMap(LLMThinking.init(rawValue:)) ?? .auto }
        set {
            defaults.set(newValue.rawValue, forKey: "chat.thinking")
            NotificationCenter.default.post(name: Self.chatThinkingDidChange, object: nil)
        }
    }

    /// 追问历史窗口里详情的正文字号（只影响显示，不发通知）。
    var chatHistoryFontSize: Double {
        get { defaults.object(forKey: "chatHistory.fontSize") as? Double ?? 14 }
        set { defaults.set(newValue, forKey: "chatHistory.fontSize") }
    }

    var translateLLMFallback: Bool {
        get { defaults.object(forKey: "translate.llmFallback") as? Bool ?? true }
        set { setTranslate(newValue, forKey: "translate.llmFallback") }
    }

    /// 术语表原文：每行 `术语 = 译法`。
    var translateGlossary: String {
        get { defaults.string(forKey: "translate.glossary") ?? "" }
        set { setTranslate(newValue, forKey: "translate.glossary") }
    }

    static let uiLanguageDidChange = Notification.Name("SoketUILanguageDidChange")

    /// 界面语言：BCP-47 代码，或 "system"（跟随系统，默认）。
    var uiLanguage: String {
        get { defaults.string(forKey: "ui.language") ?? UILanguage.system }
        set {
            guard newValue != uiLanguage else { return }
            defaults.set(newValue, forKey: "ui.language")
            NotificationCenter.default.post(name: Self.uiLanguageDidChange, object: nil)
        }
    }

    /// 实际使用的界面语言（"跟随系统"解析成具体语言）。
    var resolvedUILanguage: String {
        UILanguage.resolve(uiLanguage, preferred: Locale.preferredLanguages)
    }

    private func setTranslate(_ value: Any, forKey key: String) {
        defaults.set(value, forKey: key)
        NotificationCenter.default.post(name: Self.translateSettingsDidChange, object: nil)
    }

    private func persist() {
        let dict = Dictionary(uniqueKeysWithValues: cache.map { ($0.key.rawValue, $0.value) })
        if let data = try? JSONEncoder().encode(dict) {
            defaults.set(data, forKey: key)
        }
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }
}
