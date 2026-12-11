import Foundation

public enum RelativeTime {
    /// 中文相对时间："刚刚" / "5 分钟前" / "3 小时前" / "昨天" / "4 天前" / "9月2日" / "2025年9月2日"。
    public static func string(for date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return L("刚刚") }
        if seconds < 3600 { return L("%@ 分钟前", "\(Int(seconds / 60))") }
        if seconds < 86400 { return L("%@ 小时前", "\(Int(seconds / 3600))") }
        let days = Int(seconds / 86400)
        if days == 1 { return L("昨天") }
        if days < 7 { return L("%@ 天前", "\(days)") }
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        let nowYear = calendar.component(.year, from: now)
        // 中日韩界面用"9月2日"这种写法；其他语言交给系统按界面语言排日期（德语是 2. Sept.，英语是 Sep 2）
        if ["zh-Hans", "zh-Hant", "ja", "ko"].contains(L10n.language) {
            if c.year == nowYear { return L("%@月%@日", "\(c.month ?? 0)", "\(c.day ?? 0)") }
            return L("%@年%@月%@日", "\(c.year ?? 0)", "\(c.month ?? 0)", "\(c.day ?? 0)")
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: L10n.language)
        f.calendar = calendar
        f.setLocalizedDateFormatFromTemplate(c.year == nowYear ? "MMMd" : "yMMMd")
        return f.string(from: date)
    }
}

public enum ScreenshotFileName {
    /// `我的工具截图 yyyy-MM-dd HH.mm.ss.png`
    public static func make(date: Date = Date(), timeZone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return L("我的工具截图 %@", f.string(from: date)) + ".png"
    }
}
