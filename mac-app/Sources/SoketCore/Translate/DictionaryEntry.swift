import Foundation

/// 系统词典（DCSCopyTextDefinition）返回的纯文本解析结果。
public struct DictionaryEntry: Equatable, Sendable {
    public struct Phonetic: Equatable, Sendable {
        /// "美"、"英" 或空（只有一种读音，或中文拼音）
        public var label: String
        public var text: String

        public init(label: String, text: String) {
            self.label = label
            self.text = text
        }
    }

    public var headword: String
    public var phonetics: [Phonetic]
    public var body: String

    public init(headword: String, phonetics: [Phonetic], body: String) {
        self.headword = headword
        self.phonetics = phonetics
        self.body = body
    }

    /// 解析词典文本。词头与查询词对不上时返回 nil——系统会用"最接近"的词条兜底，
    /// 比如查 `run` 可能命中注音辞典里的"潤"，这种结果宁可不显示。
    ///
    /// 已知格式：
    /// - `apple | 美 ˈæpḷ | | 英 ˈæpl | n. 蘋果 …`
    /// - `machine learning | BrE məˌʃiːn ˈləːnɪŋ, AmE məˌʃin ˈlərnɪŋ | noun …`
    /// - `苹果 píngguǒ 名 落叶乔木…`（没有竖线）
    public static func parse(_ raw: String, query: String) -> DictionaryEntry? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        var rest = Substring(text)
        let headword: String
        if let bar = rest.range(of: " |") {
            headword = String(rest[..<bar.lowerBound])
            rest = rest[bar.lowerBound...]
        } else if query.contains(" ") {
            // 没有竖线的短语：词头就是查询词本身
            guard text.lowercased().hasPrefix(query.lowercased()) else { return nil }
            headword = String(text.prefix(query.count))
            rest = text.dropFirst(query.count)
        } else {
            let first = rest.prefix { !$0.isWhitespace }
            headword = String(first)
            rest = rest.dropFirst(first.count)
        }
        guard normalizeHeadword(headword) == normalizeHeadword(query) else { return nil }

        // 连续的 "| … |" 段都是读音
        var phonetics: [Phonetic] = []
        while true {
            let trimmed = rest.drop { $0 == " " }
            guard trimmed.first == "|" else { break }
            let afterBar = trimmed.dropFirst()
            guard let close = afterBar.firstIndex(of: "|") else { break }
            let segment = afterBar[..<close].trimmingCharacters(in: .whitespaces)
            phonetics.append(contentsOf: parsePhoneticSegment(segment))
            rest = afterBar[afterBar.index(after: close)...]
        }

        var body = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        // 例句符号前换行，读起来清楚些
        body = body.replacingOccurrences(of: #"\s*▸\s*"#, with: "\n▸ ", options: .regularExpression)
        while body.contains("\n\n") { body = body.replacingOccurrences(of: "\n\n", with: "\n") }
        if body.hasPrefix("\n") { body.removeFirst() }

        return DictionaryEntry(headword: headword, phonetics: phonetics, body: body)
    }

    static func parsePhoneticSegment(_ segment: String) -> [Phonetic] {
        guard !segment.isEmpty else { return [] }
        // "BrE xxx, AmE yyy"
        if segment.contains("BrE") || segment.contains("AmE") {
            return segment.components(separatedBy: ",").compactMap { part in
                let p = part.trimmingCharacters(in: .whitespaces)
                if p.hasPrefix("BrE ") { return Phonetic(label: "英", text: String(p.dropFirst(4))) }
                if p.hasPrefix("AmE ") { return Phonetic(label: "美", text: String(p.dropFirst(4))) }
                return p.isEmpty ? nil : Phonetic(label: "", text: p)
            }
        }
        // "美 xxx" / "英 xxx"
        for label in ["美", "英"] where segment.hasPrefix(label + " ") {
            return [Phonetic(label: label, text: String(segment.dropFirst(2)))]
        }
        return [Phonetic(label: "", text: segment)]
    }

    /// 小写、去掉音节点（ap·ple）和词条编号（rag1）。
    static func normalizeHeadword(_ s: String) -> String {
        var t = s.lowercased().replacingOccurrences(of: "·", with: "")
        while let last = t.last, last.isNumber { t.removeLast() }
        return t.trimmingCharacters(in: .whitespaces)
    }
}
