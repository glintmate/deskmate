import Foundation

/// 文字识别（OCR）结果的后处理：中英混排时在两种识别结果里选一种，并修正标点。
///
/// 背景：Vision 的"自动识别语言"按整行选模型。一行以英文为主时走英文模型，
/// 夹在中间的中文会被硬认成形状相近的字母（「翻译成」→ `llli7st`，已启用 → `EE#`）。
/// 固定中文优先的识别能认出中文，但会把英文里的半角括号、分号认成全角，纯英文的空格也略差。
/// 所以两种都跑，按行挑：中文优先那份认出的汉字更多，就用它，否则用自动识别那份。
public enum OCRText {
    /// 汉字、假名、谚文的个数。
    public static func cjkCount(_ s: String) -> Int {
        s.unicodeScalars.reduce(0) { n, u in
            switch u.value {
            case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xAC00...0xD7AF: return n + 1
            default: return n
            }
        }
    }

    /// 同一行的两种识别结果，是否该用中文优先的那份。
    public static func prefersCJKReading(auto: String, cjk: String) -> Bool {
        cjkCount(cjk) > cjkCount(auto)
    }

    /// 全角标点 → 半角：只在两边（跳过空格）都不是中日韩文字时换，中文句子里的"，（）"保持原样。
    /// 例："keys （RAG） with" → "keys (RAG) with"；"系统翻译；已启用" 不变。
    public static func normalizePunctuation(_ s: String) -> String {
        let map: [Character: Character] = [
            "（": "(", "）": ")", "；": ";", "：": ":", "，": ",", "！": "!", "？": "?", "［": "[", "］": "]",
        ]
        let chars = Array(s)
        var out = chars
        for (i, c) in chars.enumerated() {
            guard let half = map[c] else { continue }
            let before = chars[..<i].last { !$0.isWhitespace }
            let after = chars[(i + 1)...].first { !$0.isWhitespace }
            let isCJK: (Character?) -> Bool = { ch in ch.map { cjkCount(String($0)) > 0 || "（）「」『』《》【】，。；：！？、".contains($0) } ?? false }
            if !isCJK(before), !isCJK(after) { out[i] = half }
        }
        return String(out)
    }
}
