import Foundation
import os

/// 界面语言（App 自己的菜单、窗口、提示文字）。和"翻译成"的语言是两回事。
public struct UILanguage: Equatable, Hashable, Sendable {
    public let code: String
    /// 用这种语言自己写的名字（"Deutsch"）
    public let nativeName: String
    /// 英文名（"German"）
    public let englishName: String

    public static let system = "system"

    public static let all: [UILanguage] = [
        .init(code: "zh-Hans", nativeName: "中文（简体）", englishName: "Chinese (Simplified)"),
        .init(code: "zh-Hant", nativeName: "中文（繁體）", englishName: "Chinese (Traditional)"),
        .init(code: "en", nativeName: "English", englishName: "English"),
        .init(code: "ja", nativeName: "日本語", englishName: "Japanese"),
        .init(code: "ko", nativeName: "한국어", englishName: "Korean"),
        .init(code: "fr", nativeName: "Français", englishName: "French"),
        .init(code: "de", nativeName: "Deutsch", englishName: "German"),
        .init(code: "es", nativeName: "Español", englishName: "Spanish"),
    ]

    /// "跟随系统"时根据系统首选语言选一个支持的界面语言；都不支持就用英文。
    public static func resolve(_ setting: String, preferred: [String]) -> String {
        if setting != system, all.contains(where: { $0.code == setting }) { return setting }
        for id in preferred {
            let lower = id.lowercased()
            if lower.hasPrefix("zh") {
                return (lower.contains("hant") || lower.contains("-tw") || lower.contains("-hk") || lower.contains("-mo")) ? "zh-Hant" : "zh-Hans"
            }
            let base = String(lower.split(separator: "-").first ?? "")
            if all.contains(where: { $0.code == base }) { return base }
        }
        return "en"
    }

    /// 语言选择窗口里的搜索：本语言名、英文名、代码都能搜。
    public func matches(_ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return true }
        return [nativeName, englishName, code].contains { $0.localizedCaseInsensitiveContains(q) }
    }
}

/// 界面文字本地化。源文字（也就是查表的键）是简体中文，代码里写 `L("设置…")`。
///
/// - 简体中文：原样返回
/// - 繁体中文：系统 ICU 简→繁转换，再按台湾用语替换（設置→設定、剪貼板→剪貼簿…）
/// - 其他语言：查 `L10nCatalog`；缺了退回英文，英文也缺就用中文原文
public enum L10n {
    private static let state = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var language = "zh-Hans"
        var hantCache: [String: String] = [:]
    }

    /// 只在当前任务里临时换语言（测试用，不影响全局）。
    @TaskLocal public static var override: String?

    public static var language: String { override ?? state.withLock { $0.language } }

    public static func setLanguage(_ code: String) {
        state.withLock { $0.language = code }
    }

    public static func t(_ key: String) -> String {
        t(key, language: language)
    }

    public static func t(_ key: String, language: String) -> String {
        switch language {
        case "zh-Hans":
            return key
        case "zh-Hant":
            if let hit = state.withLock({ $0.hantCache[key] }) { return hit }
            let value = traditional(key)
            state.withLock { $0.hantCache[key] = value }
            return value
        default:
            return L10nCatalog.table(language)?[key] ?? L10nCatalog.table("en")?[key] ?? key
        }
    }

    /// 简体 → 台湾繁体。
    public static func traditional(_ text: String) -> String {
        var out = text.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? text
        for (from, to) in taiwanTerms { out = out.replacingOccurrences(of: from, with: to) }
        return out
    }

    /// ICU 只换字形，不换用语；这里补上界面里常见的台湾用语（先长后短）。
    static let taiwanTerms: [(String, String)] = [
        ("剪貼板", "剪貼簿"), ("設置", "設定"), ("默認", "預設"), ("視頻", "影片"), ("軟件", "軟體"),
        ("信息", "資訊"), ("文件夾", "資料夾"), ("文件", "檔案"), ("鼠標", "滑鼠"), ("屏幕", "螢幕"),
        ("網絡", "網路"), ("程序", "程式"), ("窗口", "視窗"), ("菜單", "選單"), ("搜索", "搜尋"),
        ("支持", "支援"), ("登錄", "登入"), ("數據", "資料"), ("圖標", "圖示"), ("粘貼", "貼上"),
        ("保存", "儲存"), ("加載", "載入"), ("接口", "介面"), ("地址", "位址"), ("用戶", "使用者"),
        ("設備", "裝置"), ("快捷鍵", "快速鍵"), ("錄屏", "螢幕錄製"), ("拷貝", "複製"), ("撤銷", "還原"),
        ("全屏", "全螢幕"), ("質量", "品質"), ("緩存", "快取"), ("激活", "啟用"), ("運行", "執行"),
    ]

    /// 所有用到的格式占位符（%@、%d、%ld、%.1f、%1$@ …），用于检查译文和原文是否一致。
    public static func placeholders(in s: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: #"%(\d+\$)?[-+ 0#]*\d*(\.\d+)?(l{0,2})[@dfsuxX]"#)
        let ns = s as NSString
        return regex.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }.sorted()
    }
}

/// 界面文字：`L("设置…")`；带参数时源文字里写 `%@` / `%d`：`L("共 %d 条会话", n)`。
public func L(_ key: String) -> String { L10n.t(key) }

public func L(_ key: String, _ args: CVarArg...) -> String {
    String(format: L10n.t(key), locale: Locale(identifier: L10n.language), arguments: args)
}
