import Foundation

/// 模型回答里的 ```echarts 代码块 → 本机能画的图表描述。
///
/// 只解析纯 JSON（ECharts option 的常用子集），**不执行任何 JavaScript**：
/// 不加载 ECharts 库，也不用网页视图，图表由系统的 Swift Charts 画出来。
/// 解析不了（含函数、格式不对、没有数据）就返回 nil，界面上按代码块显示。
public struct ChartSpec: Equatable, Sendable {
    public enum Kind: String, Sendable { case bar, line, pie, scatter, radar }

    public struct Point: Equatable, Sendable {
        public var series: String
        /// 类目（柱状图、折线图、饼图）；散点图为 nil。
        public var category: String?
        public var x: Double?
        public var y: Double
    }

    public var title: String?
    public var kind: Kind
    /// 柱状图横向（ECharts 里 yAxis 是类目轴）。
    public var horizontal: Bool
    /// 类目的原始顺序（画图时保持）。
    public var categories: [String]
    public var points: [Point]
    /// 数值轴：对数刻度、最小值、最大值（ECharts 的 type: "log" / min / max）。
    public var logScale = false
    public var valueMin: Double?
    public var valueMax: Double?
    /// 雷达图每个维度的最大值（和 categories 一一对应）。
    public var radarMax: [Double] = []

    public var seriesNames: [String] {
        var seen: [String] = []
        for p in points where !seen.contains(p.series) { seen.append(p.series) }
        return seen
    }

    /// 单张图最多画多少个点，防止巨大的输出卡住界面。
    public static let maxPoints = 400

    /// 一个 ```json 代码块是不是 ECharts 配置（有 series，且有坐标轴、雷达或饼图之类的图表字段）。
    /// 模型常把图表写成 ```json，这样旧回答不用重问也能显示成图。
    public static func looksLikeECharts(_ json: String) -> Bool {
        guard json.contains("\"series\"") else { return false }
        return ["\"xAxis\"", "\"yAxis\"", "\"radar\"", "\"type\": \"pie\"", "\"type\":\"pie\"", "\"title\""]
            .contains { json.contains($0) }
    }

    public static func parse(_ json: String) -> ChartSpec? {
        guard let data = json.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }

        let title: String? = {
            if let t = root["title"] as? [String: Any] { return t["text"] as? String }
            if let ts = root["title"] as? [[String: Any]] { return ts.first?["text"] as? String }
            return root["title"] as? String
        }()

        let seriesList: [[String: Any]]
        if let list = root["series"] as? [[String: Any]] { seriesList = list }
        else if let one = root["series"] as? [String: Any] { seriesList = [one] }
        else { return nil }
        guard let first = seriesList.first,
              let kind = Kind(rawValue: (first["type"] as? String ?? "bar").lowercased()) else { return nil }

        func axis(_ key: String) -> [String: Any]? {
            if let a = root[key] as? [String: Any] { return a }
            return (root[key] as? [[String: Any]])?.first
        }
        let xAxis = axis("xAxis"), yAxis = axis("yAxis")
        let horizontal = kind == .bar && (yAxis?["type"] as? String == "category" || (yAxis?["data"] != nil && xAxis?["data"] == nil))
        var categories = ((horizontal ? yAxis : xAxis)?["data"] as? [Any])?.compactMap(label) ?? []
        let valueAxis = horizontal ? xAxis : yAxis

        if kind == .radar { return parseRadar(root: root, series: seriesList, title: title) }

        var points: [Point] = []
        for (i, s) in seriesList.enumerated() {
            let type = (s["type"] as? String ?? kind.rawValue).lowercased()
            guard type == kind.rawValue || (kind != .pie && type != "pie" && Kind(rawValue: type) != nil) else { continue }
            let name = s["name"] as? String ?? (seriesList.count > 1 ? "Series \(i + 1)" : (title ?? ""))
            guard let raw = s["data"] as? [Any] else { continue }
            for (j, item) in raw.enumerated() {
                switch kind {
                case .radar:
                    continue  // 前面已经单独处理
                case .pie:
                    guard let obj = item as? [String: Any], let v = number(obj["value"]) else { continue }
                    let cat = label(obj["name"] ?? "") ?? "\(j + 1)"
                    if !categories.contains(cat) { categories.append(cat) }
                    points.append(Point(series: name, category: cat, x: nil, y: v))
                case .scatter:
                    guard let pair = item as? [Any], pair.count >= 2, let x = number(pair[0]), let y = number(pair[1]) else { continue }
                    points.append(Point(series: name, category: nil, x: x, y: y))
                case .bar, .line:
                    // 数字，或 {"value": n}，或 [类目, n]
                    var value: Double?
                    var cat: String? = j < categories.count ? categories[j] : nil
                    if let v = number(item) { value = v }
                    else if let obj = item as? [String: Any] { value = number(obj["value"]); cat = obj["name"].flatMap(label) ?? cat }
                    else if let pair = item as? [Any], pair.count >= 2 { cat = label(pair[0]); value = number(pair[1]) }
                    guard let value else { continue }
                    let category = cat ?? "\(j + 1)"
                    if !categories.contains(category) { categories.append(category) }
                    points.append(Point(series: name, category: category, x: nil, y: value))
                }
                if points.count >= maxPoints { break }
            }
        }
        guard !points.isEmpty else { return nil }
        var spec = ChartSpec(title: title?.isEmpty == true ? nil : title, kind: kind, horizontal: horizontal,
                             categories: categories, points: points)
        if kind == .bar || kind == .line {
            // 对数轴只在数值都为正时才用
            spec.logScale = valueAxis?["type"] as? String == "log" && points.allSatisfy { $0.y > 0 }
            spec.valueMin = number(valueAxis?["min"])
            spec.valueMax = number(valueAxis?["max"])
        }
        return spec
    }

    /// 雷达图：radar.indicator 是维度（名字 + 最大值），每个 data 项是一个对象的各维度分数。
    private static func parseRadar(root: [String: Any], series: [[String: Any]], title: String?) -> ChartSpec? {
        let radar = (root["radar"] as? [String: Any]) ?? (root["radar"] as? [[String: Any]])?.first
        guard let indicators = radar?["indicator"] as? [[String: Any]], indicators.count >= 3 else { return nil }
        let names = indicators.enumerated().map { i, ind in (ind["name"] as? String) ?? (ind["text"] as? String) ?? "\(i + 1)" }
        var points: [Point] = []
        var maxes = indicators.map { number($0["max"]) ?? 0 }
        for s in series where (s["type"] as? String)?.lowercased() == "radar" {
            for (j, item) in ((s["data"] as? [Any]) ?? []).enumerated() {
                let obj = item as? [String: Any]
                guard let values = (obj?["value"] as? [Any]) ?? (item as? [Any]) else { continue }
                let name = (obj?["name"] as? String) ?? "\(j + 1)"
                for (k, v) in values.prefix(names.count).enumerated() {
                    guard let y = number(v) else { continue }
                    points.append(Point(series: name, category: names[k], x: nil, y: y))
                    maxes[k] = max(maxes[k], y)
                }
                if points.count >= maxPoints { break }
            }
        }
        guard !points.isEmpty else { return nil }
        var spec = ChartSpec(title: title?.isEmpty == true ? nil : title, kind: .radar, horizontal: false,
                             categories: names, points: points)
        spec.radarMax = maxes.map { $0 > 0 ? $0 : 1 }
        return spec
    }

    private static func number(_ v: Any?) -> Double? {
        if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.doubleValue.isFinite ? n.doubleValue : nil }
        if let s = v as? String, let d = Double(s.trimmingCharacters(in: .whitespaces)) { return d }
        return nil
    }

    private static func label(_ v: Any) -> String? {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        if let obj = v as? [String: Any] { return obj["value"].flatMap(label) }
        return nil
    }
}

/// 回答里的 Markdown 图片 `![说明](https://...)`。只认 https。
public struct ChatImageRef: Equatable, Sendable {
    public var alt: String
    public var url: URL

    /// 整行只有一张图片时返回它（行内夹着文字的图片按普通文字处理）。
    public static func parseLine(_ line: String) -> ChatImageRef? {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard let m = t.wholeMatch(of: #/!\[([^\]]*)\]\((\S+?)(?:\s+"[^"]*")?\)/#) else { return nil }
        guard let url = URL(string: String(m.2)), url.scheme?.lowercased() == "https", url.host != nil else { return nil }
        return ChatImageRef(alt: String(m.1), url: url)
    }
}
