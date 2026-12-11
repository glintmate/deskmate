import Foundation
import NaturalLanguage

/// 取词范围：鼠标下的词 → 所在的句子 → 所在的行 → 所在的段落。
public enum LookupScope: String, CaseIterable, Sendable {
    case word, sentence, line, paragraph

    public var title: String {
        switch self {
        case .word: return L("词")
        case .sentence: return L("句")
        case .line: return L("行")
        case .paragraph: return L("段")
        }
    }

    /// Tab 键的下一个范围（循环）。
    public func next(among available: [LookupScope]) -> LookupScope {
        guard let i = available.firstIndex(of: self), !available.isEmpty else { return available.first ?? self }
        return available[(i + 1) % available.count]
    }
}

/// 在一段上下文里按范围找出鼠标所在的片段。返回 UTF-16 的 NSRange（与辅助功能接口的位置一致），已去掉首尾空白。
public enum TextScopes {
    /// 鼠标所在的句子。
    public static func sentenceRange(in text: String, atUTF16Offset offset: Int) -> NSRange? {
        let utf16 = text.utf16
        guard offset >= 0, offset < utf16.count else { return nil }
        let index = utf16.index(utf16.startIndex, offsetBy: offset)
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        var found: Range<String.Index>?
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            if range.contains(index) { found = range; return false }
            return range.lowerBound <= index
        }
        guard let found else { return nil }
        return trimmed(NSRange(found, in: text), in: text)
    }

    /// 鼠标所在的硬换行行（两个 \n 之间）。自动折行的"视觉行"需要由辅助功能接口或文字识别提供。
    public static func lineRange(in text: String, atUTF16Offset offset: Int) -> NSRange? {
        let ns = text as NSString
        guard offset >= 0, offset < ns.length else { return nil }
        let r = ns.lineRange(for: NSRange(location: offset, length: 0))
        return trimmed(r, in: text)
    }

    /// 鼠标所在的段落（换行符分隔；空行、单个换行都算段落边界，与大多数编辑器一致）。
    public static func paragraphRange(in text: String, atUTF16Offset offset: Int) -> NSRange? {
        let ns = text as NSString
        guard offset >= 0, offset < ns.length else { return nil }
        return trimmed(ns.paragraphRange(for: NSRange(location: offset, length: 0)), in: text)
    }

    /// 去掉首尾空白和换行；全是空白时返回 nil。
    public static func trimmed(_ range: NSRange, in text: String) -> NSRange? {
        let ns = text as NSString
        var lo = range.location, hi = range.location + range.length
        let ws = CharacterSet.whitespacesAndNewlines
        while lo < hi, let s = UnicodeScalar(ns.character(at: lo)), ws.contains(s) { lo += 1 }
        while hi > lo, let s = UnicodeScalar(ns.character(at: hi - 1)), ws.contains(s) { hi -= 1 }
        return hi > lo ? NSRange(location: lo, length: hi - lo) : nil
    }

    /// 把多行文字拼成一段：中日文之间不加空格，其余加一个空格；英文行尾连字符断词（gen- / eration）接回去。
    public static func joinLines(_ lines: [String]) -> String {
        joinLinesWithOffsets(lines).text
    }

    /// 同 `joinLines`，并给出每行在拼接结果里的位置（UTF-16 NSRange，基于去掉首尾空白后的行；空行为 nil）。
    /// 文字识别取整句时，用它把句子范围映射回每一行，再算屏幕上的矩形。
    public static func joinLinesWithOffsets(_ lines: [String]) -> (text: String, ranges: [NSRange?]) {
        var out = ""
        var ranges: [NSRange?] = []
        var prevIndex: Int?
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty else { ranges.append(nil); continue }
            if let last = out.last, let first = t.first,
               !(TermTokenizer.isCJK(last) && TermTokenizer.isCJK(first)) {
                if last == "-", out.count >= 2, out[out.index(out.endIndex, offsetBy: -2)].isLetter, first.isLowercase {
                    out.removeLast()
                    // 上一行少了结尾的连字符
                    if let p = prevIndex, let r = ranges[p] { ranges[p] = NSRange(location: r.location, length: r.length - 1) }
                } else {
                    out += " "
                }
            }
            let location = out.utf16.count
            out += t
            ranges.append(NSRange(location: location, length: t.utf16.count))
            prevIndex = ranges.count - 1
        }
        return (out, ranges)
    }
}
