import Foundation
import NaturalLanguage

/// 从一段文字里取出"光标所在的词"，并把代码标识符转成可翻译的形式。
///
/// 系统分词器会把 `Node.js` 拆成 `Node` 和 `js`、把 `C++` 截成 `C`，
/// 对技术文本不友好，所以字母文字按自定义规则取词，中日文再交给 NLTokenizer。
public enum TermTokenizer {
    /// 字母文字的"词内"字符：字母、数字，以及术语里常见的连接符。
    static func isTermCharacter(_ c: Character) -> Bool {
        if c.isLetter && !isCJK(c) { return true }
        if c.isNumber { return true }
        return "-_.+#'’".contains(c)
    }

    static func isCJK(_ c: Character) -> Bool {
        guard let s = c.unicodeScalars.first else { return false }
        switch s.value {
        case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF,
             0xAC00...0xD7AF, 0x1100...0x11FF, 0x3130...0x318F, 0x20000...0x2FFFF:
            return true
        default:
            return false
        }
    }

    /// 取出 `offset`（UTF-16 偏移，与辅助功能接口返回的位置一致）处的词。
    /// 光标落在空白或标点上时返回 nil。
    public static func term(in text: String, atUTF16Offset offset: Int) -> String? {
        let utf16 = text.utf16
        guard offset >= 0, offset < utf16.count else { return nil }
        let idx = utf16.index(utf16.startIndex, offsetBy: offset)
        return term(in: text, at: text.rangeOfComposedCharacterSequence(at: idx).lowerBound)
    }

    public static func term(in text: String, at index: String.Index) -> String? {
        guard index < text.endIndex else { return nil }
        let c = text[index]
        if isCJK(c) { return cjkWord(in: text, at: index) }
        guard isTermCharacter(c), c.isLetter || c.isNumber || "+#".contains(c) else { return nil }

        var lower = index
        while lower > text.startIndex {
            let prev = text.index(before: lower)
            guard isTermCharacter(text[prev]) else { break }
            lower = prev
        }
        var upper = text.index(after: index)
        while upper < text.endIndex, isTermCharacter(text[upper]) { upper = text.index(after: upper) }

        return trimConnectors(String(text[lower..<upper]))
    }

    /// 去掉首尾不属于词的连接符：句号、引号、横线；保留 `C++`、`C#` 结尾的符号。
    static func trimConnectors(_ s: String) -> String? {
        var t = Substring(s)
        while let f = t.first, "-_.'’+#".contains(f) { t = t.dropFirst() }
        while let l = t.last, "-_.'’".contains(l) { t = t.dropLast() }
        // 结尾的 "+"/"#" 只在 1–2 个字母后保留（C++、C#、F#、g++），否则去掉
        let core = t.prefix { !"+#".contains($0) }
        if core.count != t.count, !(1...2).contains(core.count) || !core.allSatisfy(\.isLetter) {
            t = core
        }
        return t.isEmpty ? nil : String(t)
    }

    static func cjkWord(in text: String, at index: String.Index) -> String? {
        // 只取光标所在的那一段连续中日韩文字来分词（最多前后 20 个字）。
        // 整行交给分词器时，英文为主的行会被当成英文，中文就被拆成单字："…translation；已启用 means" → 已 / 启 / 用。
        var lower = index, upper = text.index(after: index)
        var steps = 0
        while lower > text.startIndex, steps < 20 {
            let prev = text.index(before: lower)
            guard isCJK(text[prev]) else { break }
            lower = prev; steps += 1
        }
        steps = 0
        while upper < text.endIndex, steps < 20, isCJK(text[upper]) {
            upper = text.index(after: upper); steps += 1
        }
        let run = String(text[lower..<upper])
        let hit = run.index(run.startIndex, offsetBy: text.distance(from: lower, to: index))

        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = run
        tokenizer.setLanguage(language(ofCJKRun: run))
        var found: String?
        tokenizer.enumerateTokens(in: run.startIndex..<run.endIndex) { range, _ in
            if range.contains(hit) {
                found = String(run[range])
                return false
            }
            return true
        }
        return found ?? String(text[index])
    }

    /// 一段中日韩文字是哪种语言：有假名是日文，有谚文是韩文，否则按简繁判断中文。
    static func language(ofCJKRun run: String) -> NLLanguage {
        if run.unicodeScalars.contains(where: { (0x3040...0x30FF).contains($0.value) }) { return .japanese }
        if run.unicodeScalars.contains(where: { (0xAC00...0xD7AF).contains($0.value) }) { return .korean }
        return LanguageGuess.detect(run) == "zh-Hant" ? .traditionalChinese : .simplifiedChinese
    }

    // MARK: - 标识符

    /// 代码标识符转成普通词组，用于翻译：`getUserName` → `get user name`，`MAX_RETRY_COUNT` → `max retry count`。
    /// 普通单词、品牌词（`iPhone`、`JavaScript`、`GitHub`）原样返回。
    public static func humanize(_ term: String) -> String {
        guard isIdentifierLike(term) else { return term }
        return splitWords(term).map { w in
            // 驼峰里的全大写缩写保留（HTTP），其余转小写
            w.count > 1 && w == w.uppercased() && !term.contains("_") ? w : w.lowercased()
        }.joined(separator: " ")
    }

    /// 按下划线、横线和大小写边界拆词：getUser → get|User；HTTPServer → HTTP|Server。
    static func splitWords(_ term: String) -> [String] {
        var words: [String] = []
        var current = ""
        let chars = Array(term)
        for (i, c) in chars.enumerated() {
            if c == "_" || c == "-" {
                if !current.isEmpty { words.append(current) }
                current = ""
                continue
            }
            if c.isUppercase, !current.isEmpty {
                let prev = chars[i - 1]
                let next = i + 1 < chars.count ? chars[i + 1] : nil
                if prev.isLowercase || prev.isNumber || (prev.isUppercase && (next?.isLowercase ?? false)) {
                    words.append(current)
                    current = ""
                }
            }
            current.append(c)
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    /// 是否像代码标识符：含下划线；或小写开头、长度 ≥ 7 且能拆成多个词（`useState`）；
    /// 或大写开头且能拆成 3 个以上词（`UserServiceImpl`、`HTTPServerError`）。
    /// `iPhone`、`JavaScript`、`GitHub` 这类品牌词不算。
    public static func isIdentifierLike(_ term: String) -> Bool {
        guard let first = term.first, term.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { return false }
        if term.contains("_") { return term.contains(where: \.isLetter) }
        let n = splitWords(term).count
        return first.isLowercase ? (term.count >= 7 && n >= 2) : n >= 3
    }
}
