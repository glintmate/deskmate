import Foundation
import NaturalLanguage

/// 翻译支持的语言（BCP-47 代码 + 显示名）。
public struct TranslateLanguage: Equatable, Hashable, Sendable {
    public let code: String
    public let title: String

    public init(code: String, title: String) {
        self.code = code
        self.title = title
    }

    public static let all: [TranslateLanguage] = [
        .init(code: "zh-Hans", title: "简体中文"),
        .init(code: "zh-Hant", title: "繁體中文"),
        .init(code: "en", title: "English"),
        .init(code: "ja", title: "日本語"),
        .init(code: "ko", title: "한국어"),
        .init(code: "fr", title: "Français"),
        .init(code: "de", title: "Deutsch"),
        .init(code: "es", title: "Español"),
        .init(code: "it", title: "Italiano"),
        .init(code: "pt", title: "Português"),
        .init(code: "ru", title: "Русский"),
        .init(code: "ar", title: "العربية"),
        .init(code: "th", title: "ไทย"),
        .init(code: "vi", title: "Tiếng Việt"),
        .init(code: "id", title: "Bahasa Indonesia"),
        .init(code: "tr", title: "Türkçe"),
        .init(code: "nl", title: "Nederlands"),
        .init(code: "pl", title: "Polski"),
        .init(code: "uk", title: "Українська"),
        .init(code: "hi", title: "हिन्दी"),
    ]

    /// 弹窗里"英 → 简中"这类方向标签：中文界面用简称，其他界面用系统按界面语言给出的语言名（"English → Chinese, Simplified"）。
    public static func shortName(_ code: String) -> String {
        let ui = L10n.language
        if ui == "zh-Hans" { return chineseShortName(code) }
        if ui == "zh-Hant" { return L10n.traditional(chineseShortName(code)) }
        let locale = Locale(identifier: ui)
        let name = locale.localizedString(forIdentifier: code) ?? locale.localizedString(forLanguageCode: code) ?? code
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    static func chineseShortName(_ code: String) -> String {
        switch code {
        case "zh-Hans": return "简中"
        case "zh-Hant": return "繁中"
        case "en": return "英"
        case "ja": return "日"
        case "ko": return "韩"
        case "fr": return "法"
        case "de": return "德"
        case "es": return "西"
        case "it": return "意"
        case "pt": return "葡"
        case "ru": return "俄"
        default: return all.first { $0.code == code }?.title ?? code
        }
    }

    /// 根据系统首选语言推一个默认目标语言。
    public static func defaultTarget(preferredLanguages: [String]) -> String {
        for id in preferredLanguages {
            let lower = id.lowercased()
            if lower.hasPrefix("zh") {
                return (lower.contains("hant") || lower.contains("-tw") || lower.contains("-hk")) ? "zh-Hant" : "zh-Hans"
            }
            let base = String(lower.split(separator: "-").first ?? "")
            if let lang = all.first(where: { $0.code == base }) { return lang.code }
        }
        return "zh-Hans"
    }

    /// "zh-Hans" → "zh"，"en" → "en"
    public static func base(_ code: String) -> String {
        String(code.split(separator: "-").first ?? Substring(code))
    }

    /// 设置里的 1–3 种"翻译成"语言：去重、去空，至少有一种。
    public static func normalizedTargets(_ codes: [String], fallback: String) -> [String] {
        var seen: Set<String> = []
        let list = codes.filter { !$0.isEmpty && seen.insert($0).inserted }
        return list.isEmpty ? [fallback] : Array(list.prefix(3))
    }
}

/// 决定一段文字翻译成什么语言、按什么源语言翻。
///
/// 规则：译文语言由用户设置决定（1–3 种，第一种为主）。不管原文混了几种语言，都译成第一种；
/// 只有原文**基本全是**第一种语言时（再译一遍没有意义），才改用第二种。弹窗里还可以手动切换。
public enum TargetPicker {
    public struct Choice: Equatable, Sendable {
        /// 给系统翻译用的源语言（只能是一种：取原文里占比最大的"外语"）
        public var source: String
        public var target: String
        /// 原文基本全是 target（只配了一种语言、又指向了这种语言的文字时）
        public var alreadyInTarget: Bool
        public init(source: String, target: String, alreadyInTarget: Bool) {
            self.source = source; self.target = target; self.alreadyInTarget = alreadyInTarget
        }
    }

    /// 原文里属于某种语言的文字占多少才算"基本全是"。
    public static let pureThreshold = 0.8

    public static func choose(text: String, targets: [String]) -> Choice {
        let targets = targets.isEmpty ? ["en"] : targets
        let main = targets[0]
        if isMostly(text, in: main) {
            if targets.count > 1 {
                return Choice(source: main, target: targets[1], alreadyInTarget: false)
            }
            return Choice(source: main, target: main, alreadyInTarget: true)
        }
        return Choice(source: foreignSource(text, excluding: main), target: main, alreadyInTarget: false)
    }

    /// 文字是不是基本全是这种语言。
    public static func isMostly(_ text: String, in language: String) -> Bool {
        let c = LanguageGuess.countScripts(text)
        guard c.letters > 0 else { return false }
        let weighted = LanguageGuess.weightedTotal(c)
        let share: Double
        switch TranslateLanguage.base(language) {
        case "zh":
            guard c.kana == 0 else { return false }
            share = Double(c.han * LanguageGuess.hanWeight) / weighted
        case "ja": share = Double((c.han + c.kana) * LanguageGuess.hanWeight) / weighted
        case "ko": share = Double(c.hangul * LanguageGuess.hanWeight) / weighted
        case "ru", "uk": share = Double(c.cyrillic) / weighted
        case "ar": share = Double(c.arabic) / weighted
        case "th": share = Double(c.thai) / weighted
        default:
            // 拉丁字母语言：字母占比够高，且整体识别出来就是这种语言
            share = Double(c.latin) / weighted
            guard share >= pureThreshold else { return false }
            return TranslateLanguage.base(LanguageGuess.detect(text, preferred: [language])) == TranslateLanguage.base(language)
        }
        return share >= pureThreshold
    }

    /// 原文里占比最大、且不是目标语言的那种语言。混排时目标语言的部分先去掉再判断。
    static func foreignSource(_ text: String, excluding target: String) -> String {
        let detected = LanguageGuess.detect(text, preferred: [target])
        guard TranslateLanguage.base(detected) == TranslateLanguage.base(target) else { return detected }
        let stripped = LanguageGuess.removingScript(of: target, from: text)
        guard LanguageGuess.countScripts(stripped).letters > 0 else { return detected }
        return LanguageGuess.detect(stripped)
    }
}

/// 文字的粗略类别：决定是否查词典、是否显示音标和分美/英发音。
public enum TextKind: String, Sendable {
    /// 单个词、缩写或术语（`RAG`、`k8s`、`Node.js`、`苹果`）
    case word
    /// 短语（`machine learning`、`out of the box`）
    case phrase
    /// 句子或段落
    case sentence

    /// 判断一段（已去掉首尾空白的）文字属于哪一类。
    /// - Parameters:
    ///   - text: 要翻译的文字，非空
    ///   - language: `LanguageGuess.detect` 的结果，如 "en"、"zh-Hans"、"ja"
    public static func classify(_ text: String, language: String) -> TextKind {
        let counts = LanguageGuess.countScripts(text)
        // 中日文没有空格：按字数判断，有句读就是句子
        if counts.han + counts.kana > counts.latin {
            if text.contains(where: { "。！？；，、!?;,".contains($0) }) { return .sentence }
            let n = text.filter { !$0.isWhitespace && !$0.isPunctuation }.count
            return n <= 4 ? .word : (n <= 10 ? .phrase : .sentence)
        }
        let tokens = text.split(whereSeparator: \.isWhitespace)
        if tokens.count == 1 { return text.count <= 48 ? .word : .sentence }
        // 句末标点、逗号、分号说明是句子；词内的点（Node.js、e.g.）不算
        let endsSentence = tokens.count > 1 && text.last.map { ".?!;:。？！".contains($0) } == true
        let hasClausePunctuation = text.contains(where: { ",;，；".contains($0) })
        if tokens.count <= 4, !endsSentence, !hasClausePunctuation { return .phrase }
        return .sentence
    }
}

/// 离线识别文字的语言。
public enum LanguageGuess {
    struct ScriptCounts {
        var han = 0, kana = 0, hangul = 0, latin = 0, cyrillic = 0, arabic = 0, thai = 0, other = 0
        var letters: Int { han + kana + hangul + latin + cyrillic + arabic + thai + other }
    }

    /// 统计模型最高概率低于这个值时视为"拿不准"。真正的法语/德语句子通常在 0.9 以上。
    static let uncertainThreshold = 0.6

    /// 一个汉字/假名/谚文大约顶一个词（约 3 个拉丁字母），比较占比时按这个加权。
    static let hanWeight = 3

    static func weightedTotal(_ c: ScriptCounts) -> Double {
        Double((c.han + c.kana + c.hangul) * hanWeight + c.latin + c.cyrillic + c.arabic + c.thai + c.other)
    }

    /// 去掉某种语言所用文字的字符（混排时找"另一种语言"用）。
    static func removingScript(of language: String, from text: String) -> String {
        let base = TranslateLanguage.base(language)
        let scalars = text.unicodeScalars.filter { s in
            let v = s.value
            let isHan = (0x3400...0x4DBF).contains(v) || (0x4E00...0x9FFF).contains(v) || (0xF900...0xFAFF).contains(v)
            let isKana = (0x3040...0x30FF).contains(v)
            let isHangul = (0xAC00...0xD7AF).contains(v)
            let isLatin = (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) || (0xC0...0x24F).contains(v)
            let isCyrillic = (0x400...0x4FF).contains(v)
            switch base {
            case "zh": return !isHan
            case "ja": return !(isHan || isKana)
            case "ko": return !isHangul
            case "ru", "uk": return !isCyrillic
            case "ar", "th": return true
            default: return !isLatin
            }
        }
        return String(String.UnicodeScalarView(scalars))
    }

    static func countScripts(_ text: String) -> ScriptCounts {
        var c = ScriptCounts()
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9F: c.kana += 1
            case 0x1100...0x11FF, 0x3130...0x318F, 0xAC00...0xD7AF: c.hangul += 1
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2FFFF: c.han += 1
            case 0x0041...0x005A, 0x0061...0x007A, 0x00C0...0x024F: c.latin += 1
            case 0x0400...0x04FF: c.cyrillic += 1
            case 0x0600...0x06FF: c.arabic += 1
            case 0x0E00...0x0E7F: c.thai += 1
            default:
                if CharacterSet.letters.contains(scalar) { c.other += 1 }
            }
        }
        return c
    }

    /// 返回 BCP-47 代码（"en"、"zh-Hans"、"ja" …）。
    /// - Parameter preferred: 用户常用语言（通常是目标语言和第二语言），用来给统计模型加权，短文本更准。
    public static func detect(_ text: String, preferred: [String] = []) -> String {
        let c = countScripts(text)
        // 先看文字系统：这几种几乎不会认错
        if c.kana > 0 { return "ja" }
        if c.hangul > 0 && c.hangul >= c.han { return "ko" }
        // 汉字按权重和其他文字比较：英文段落里夹几个中文词，仍然是英文
        if c.han > 0 && Double(c.han * hanWeight) * 2 >= weightedTotal(c) {
            // 中文简繁交给模型判断，只在这两者里选
            let r = NLLanguageRecognizer()
            r.languageConstraints = [.simplifiedChinese, .traditionalChinese]
            r.processString(text)
            return r.dominantLanguage == .traditionalChinese ? "zh-Hant" : "zh-Hans"
        }
        if c.thai > 0 { return "th" }
        if c.arabic > 0 { return "ar" }

        let r = NLLanguageRecognizer()
        let isShort = c.latin + c.cyrillic < 24
        if isShort {
            // 只给短文本加先验；长句交给模型自己判断，否则会把法语句子也拉成英文
            var hints: [NLLanguage: Double] = [.english: 0.6]
            for code in preferred where code != "zh-Hans" && code != "zh-Hant" {
                hints[NLLanguage(rawValue: code), default: 0] += 0.3
            }
            r.languageHints = hints
        }
        r.processString(text)
        let top = r.languageHypotheses(withMaximum: 2)
        guard let (lang, p) = top.max(by: { $0.value < $1.value }) else { return "en" }

        // 字母文字的短文本（单词、缩写、术语）模型很容易认错，比如 "die" 被认成德语：
        // 除非把握很大，否则按英文处理
        if isShort, c.cyrillic == 0, c.latin > 0, lang != .english, p < 0.9 { return "en" }
        // 长一点但模型拿不准（比如 "Milvus / Pinecone / Qdrant" 这类专有名词列表，法语 0.26 vs 英语 0.25）：
        // 拉丁字母文字按英文处理——产品名、术语、代码基本都是英文
        if !isShort, c.cyrillic == 0, c.latin > 0, lang != .english, p < uncertainThreshold { return "en" }
        if c.cyrillic > 0 && lang != .russian && lang != .ukrainian { return "ru" }
        return normalize(lang)
    }

    static func normalize(_ lang: NLLanguage) -> String {
        switch lang {
        case .simplifiedChinese: return "zh-Hans"
        case .traditionalChinese: return "zh-Hant"
        default: return lang.rawValue
        }
    }
}

/// 中文拼音、日文假名读音（离线，系统自带转换）。
public enum Romanization {
    /// "苹果" → "píng guǒ"
    public static func pinyin(_ text: String) -> String? {
        guard LanguageGuess.countScripts(text).han > 0 else { return nil }
        let latin = text.applyingTransform(.mandarinToLatin, reverse: false)
        return latin?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// "日本語" → "にほんご"（汉字词按系统分词转写，只用于词和短语）。
    public static func japaneseReading(_ text: String) -> String? {
        let cf = text as CFString
        let range = CFRange(location: 0, length: CFStringGetLength(cf))
        let locale = Locale(identifier: "ja") as CFLocale
        guard let tokenizer = CFStringTokenizerCreate(nil, cf, range, kCFStringTokenizerUnitWord, locale) else { return nil }
        var parts: [String] = []
        while CFStringTokenizerAdvanceToNextToken(tokenizer) != [] {
            if let latin = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String,
               let kana = latin.applyingTransform(.latinToHiragana, reverse: false) {
                parts.append(kana)
            }
        }
        let reading = parts.joined()
        return reading.isEmpty || reading == text ? nil : reading
    }
}
