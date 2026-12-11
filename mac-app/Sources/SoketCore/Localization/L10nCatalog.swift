import Foundation

/// 各语言的译文表（键是简体中文源文字）。由 Catalog_*.swift 提供。
public enum L10nCatalog {
    public static func table(_ language: String) -> [String: String]? {
        switch language {
        case "en": return en
        case "ja": return ja
        case "ko": return ko
        case "fr": return fr
        case "de": return de
        case "es": return es
        default: return nil
        }
    }

    /// 已翻译成外文的语言（繁中走自动转换）。
    public static let translatedLanguages = ["en", "ja", "ko", "fr", "de", "es"]
}
