import AppKit
import Charts
import SoketCore
import SwiftUI

/// 把模型回答渲染成富文本：支持 **粗体**、*斜体*、`代码`、```代码块```、列表和标题，
/// 外加 ```echarts 图表（本机 Swift Charts 画，不跑 JavaScript）和点击后才加载的 https 图片。
///
/// 安全边界：回答里的 Markdown 链接只保留文字，网址不识别；唯一可点的是本 App 自己的
/// `soket-image:`（加载图片）和 `soket-reasoning:`（展开思考过程）两种内部链接，
/// 由视图代理处理，从不交给系统打开。
@MainActor
enum ChatRenderer {
    static let imageScheme = "soket-image"
    static let reasoningScheme = "soket-reasoning"
    static let actionScheme = "soket-action"
    /// 压缩分隔线的展开状态用这个 key（消息序号都 ≥ 0）。
    static let compactionKey = -1

    static let chartScheme = "soket-chart"

    enum Click { case none, redraw, compact, chart(ChartSpec) }

    /// 对话里出现过的图表（点击放大时按编号找回）。
    private static var charts: [ChartSpec] = []
    private static var chartIDs: [String: Int] = [:]

    private static func chartID(_ spec: ChartSpec) -> Int {
        if let id = chartIDs[spec.hashKey] { return id }
        if charts.count > 200 { charts.removeAll(); chartIDs.removeAll() }
        charts.append(spec)
        chartIDs[spec.hashKey] = charts.count - 1
        return charts.count - 1
    }

    /// - Parameter width: 图表和图片的最大宽度（点）。
    static func render(_ text: String, font: NSFont, width: CGFloat) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let mono = NSFont.monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular)
        let parts = text.components(separatedBy: "```")
        for (i, part) in parts.enumerated() {
            if i % 2 == 1 {
                var lines = part.components(separatedBy: "\n")
                var language = ""
                if let first = lines.first, !first.contains(" "), first.count < 20 {
                    language = first.lowercased()
                    lines.removeFirst()
                }
                let code = lines.joined(separator: "\n").trimmingCharacters(in: .newlines)
                let closed = i < parts.count - 1
                // ```echarts，或者内容像 ECharts 配置的 ```json / 无语言标记的代码块
                let isChart = language == "echarts" || language == "chart"
                    || ((language == "json" || language.isEmpty) && ChartSpec.looksLikeECharts(code))
                if isChart {
                    if !closed {
                        out.append(caption("\n" + L("正在生成图表…") + "\n", font: font))
                        continue
                    }
                    if let spec = ChartSpec.parse(code), let image = ChartImage.render(spec, width: width) {
                        // 图和下面的「放大查看」都能点：打开可交互的大图窗口
                        let link = URL(string: "\(chartScheme):\(chartID(spec))")!
                        out.append(NSAttributedString(string: "\n"))
                        let chart = NSMutableAttributedString(attributedString: attachment(image))
                        chart.addAttribute(.link, value: link, range: NSRange(location: 0, length: chart.length))
                        out.append(chart)
                        out.append(NSAttributedString(string: "\n"))
                        out.append(NSAttributedString(string: "⤢ " + L("放大查看（可悬停看数值）"), attributes: [
                            .font: NSFont.systemFont(ofSize: max(10, font.pointSize - 2)),
                            .foregroundColor: NSColor.controlAccentColor,
                            .link: link, .underlineStyle: 0,
                        ]))
                        out.append(NSAttributedString(string: "\n"))
                        continue
                    }
                }
                // 代码块：圆角浅底卡片
                out.append(NSAttributedString(string: "\n"))
                let block = NSMutableAttributedString(string: code + "\n", attributes: [
                    .font: mono, .foregroundColor: NSColor.labelColor.withAlphaComponent(0.8)])
                block.addAttribute(.paragraphStyle, value: RoundedTextBlock.paragraph(
                    color: NSColor.secondaryLabelColor.withAlphaComponent(0.08), padding: 10),
                    range: NSRange(location: 0, length: block.length))
                out.append(block)
                continue
            }
            let lines = part.components(separatedBy: "\n")
            let gapFont = NSFont.systemFont(ofSize: max(5, font.pointSize * 0.45))
            for (j, raw) in lines.enumerated() {
                // 空行只留一点间距（字号大时整行空白太占地方）；连续空行合成一个
                if j > 0, raw.trimmingCharacters(in: .whitespaces).isEmpty,
                   lines[j - 1].trimmingCharacters(in: .whitespaces).isEmpty { continue }
                if j > 0 {
                    let previousEmpty = lines[j - 1].trimmingCharacters(in: .whitespaces).isEmpty
                    out.append(NSAttributedString(string: "\n", attributes: [.font: previousEmpty ? gapFont : font]))
                }
                if let image = ChatImageRef.parseLine(raw) {
                    out.append(imageLine(image, font: font, width: width))
                    continue
                }
                var line = raw
                var lineFont = font
                if let m = line.range(of: #"^#{1,6}\s+"#, options: .regularExpression) {
                    line.removeSubrange(m)
                    lineFont = NSFont.systemFont(ofSize: font.pointSize, weight: .semibold)
                } else if let m = line.range(of: #"^(\s*)[-*+]\s+"#, options: .regularExpression) {
                    let indent = String(line[m].prefix { $0 == " " })
                    line.replaceSubrange(m, with: indent + "• ")
                }
                out.append(inline(line, font: lineFont, mono: mono))
            }
        }
        return out
    }

    /// 思考过程：一行可点的标题（展开 / 收起），展开时下面是灰色小字。
    /// `key` 用来区分是哪条消息的思考过程（点击时原样传回）。
    static func reasoning(_ text: String, expanded: Bool, live: Bool, key: Int, font: NSFont) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let small = NSFont.systemFont(ofSize: max(10, font.pointSize - 2))
        let title = live ? L("思考中…") : L("思考过程（%@ 字）", "\(text.count)")
        out.append(NSAttributedString(string: (expanded ? "▾ " : "▸ ") + title, attributes: [
            .font: small,
            .foregroundColor: NSColor.secondaryLabelColor,
            .link: URL(string: "\(reasoningScheme):\(key)")!,
            .underlineStyle: 0,
        ]))
        if expanded {
            let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
            out.append(NSAttributedString(string: "\n" + body, attributes: [
                .font: small, .foregroundColor: NSColor.tertiaryLabelColor]))
        }
        return out
    }

    /// 视图代理里调用：处理本 App 的内部链接。其它任何链接都吞掉、不打开。
    static func handleClick(_ link: Any, expanded: inout Set<Int>) -> Click {
        let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
        guard let url else { return .none }
        switch url.scheme {
        case imageScheme:
            if let target = imageURL(from: url) { ChatImageLoader.shared.load(target) }
            return .none
        case reasoningScheme:
            guard let key = Int(url.absoluteString.dropFirst(reasoningScheme.count + 1)) else { return .none }
            if expanded.contains(key) { expanded.remove(key) } else { expanded.insert(key) }
            return .redraw
        case actionScheme:
            return url.absoluteString.hasSuffix(":compact") ? .compact : .none
        case chartScheme:
            guard let id = Int(url.absoluteString.dropFirst(chartScheme.count + 1)), charts.indices.contains(id) else { return .none }
            return .chart(charts[id])
        default:
            return .none
        }
    }

    /// 压缩分隔线："已压缩以上 N 条 · 约 X → Y tokens"，点开看摘要。
    static func compactionDivider(_ c: ChatCompaction, expanded: Bool, font: NSFont) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let small = NSFont.systemFont(ofSize: max(10, font.pointSize - 2))
        let after = ChatCompactor.estimateTokens(c.summary)
        let title = L("已压缩以上 %@ 条消息 · 约 %@ → %@ tokens", "\(c.coveredCount)", "\(c.tokensBefore)", "\(after)")
        out.append(NSAttributedString(string: "── " + (expanded ? "▾ " : "▸ ") + title + " ──", attributes: [
            .font: small,
            .foregroundColor: NSColor.secondaryLabelColor,
            .link: URL(string: "\(reasoningScheme):\(compactionKey)")!,
            .underlineStyle: 0,
        ]))
        if expanded {
            out.append(NSAttributedString(string: "\n" + L("发给模型的摘要（代替以上消息）："), attributes: [
                .font: small, .foregroundColor: NSColor.tertiaryLabelColor]))
            let body = NSMutableAttributedString(attributedString: render(c.summary, font: small, width: 400))
            body.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: NSRange(location: 0, length: body.length))
            out.append(NSAttributedString(string: "\n"))
            out.append(body)
        }
        return out
    }

    /// 对话较长时的提示，带一个可点的「压缩」。
    static func compactHint(tokens: Int, font: NSFont) -> NSAttributedString {
        let small = NSFont.systemFont(ofSize: max(10, font.pointSize - 2))
        let out = NSMutableAttributedString(string: L("对话较长（约 %@ tokens），压缩可以省流量和算力", "\(tokens)") + " · ", attributes: [
            .font: small, .foregroundColor: NSColor.secondaryLabelColor])
        out.append(NSAttributedString(string: L("压缩上下文"), attributes: [
            .font: small, .foregroundColor: NSColor.controlAccentColor,
            .link: URL(string: "\(actionScheme):compact")!, .underlineStyle: 0,
        ]))
        return out
    }

    // MARK: - 图片

    private static func imageLine(_ ref: ChatImageRef, font: NSFont, width: CGFloat) -> NSAttributedString {
        let host = ref.url.host ?? ""
        switch ChatImageLoader.shared.state(ref.url) {
        case .loaded(let image):
            return attachment(image, maxWidth: width, maxHeight: 320)
        case .loading:
            return caption("🖼 " + L("图片加载中…") + " · " + host, font: font)
        case .failed(let reason):
            return caption("🖼 " + L("图片加载失败：%@", reason) + " · " + host, font: font)
        case nil:
            let label = ref.alt.isEmpty ? L("图片") : ref.alt
            var comps = URLComponents()
            comps.scheme = imageScheme
            comps.path = "load"
            comps.queryItems = [URLQueryItem(name: "u", value: ref.url.absoluteString)]
            let text = NSMutableAttributedString(string: "🖼 \(label) · \(host) — " + L("点击加载"), attributes: [
                .font: NSFont.systemFont(ofSize: max(10, font.pointSize - 1)),
                .foregroundColor: NSColor.controlAccentColor,
            ])
            if let link = comps.url { text.addAttribute(.link, value: link, range: NSRange(location: 0, length: text.length)) }
            return text
        }
    }

    private static func imageURL(from link: URL) -> URL? {
        let value = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "u" }?.value
        guard let value, let url = URL(string: value), url.scheme == "https" else { return nil }
        return url
    }

    private static func attachment(_ image: NSImage, maxWidth: CGFloat? = nil, maxHeight: CGFloat? = nil) -> NSAttributedString {
        var size = image.size
        if let maxWidth, size.width > maxWidth { size = NSSize(width: maxWidth, height: size.height * maxWidth / size.width) }
        if let maxHeight, size.height > maxHeight { size = NSSize(width: size.width * maxHeight / size.height, height: maxHeight) }
        let a = NSTextAttachment()
        a.image = image
        a.bounds = NSRect(origin: .zero, size: size)
        return NSAttributedString(attachment: a)
    }

    private static func caption(_ text: String, font: NSFont) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: max(10, font.pointSize - 1)), .foregroundColor: NSColor.secondaryLabelColor])
    }

    // MARK: - 行内

    /// 行内 Markdown → 字体样式。链接只保留文字。
    static func inline(_ line: String, font: NSFont, mono: NSFont) -> NSAttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard let md = try? AttributedString(markdown: line, options: options) else {
            return NSAttributedString(string: line, attributes: [.font: font, .foregroundColor: NSColor.labelColor])
        }
        let out = NSMutableAttributedString()
        for run in md.runs {
            let text = String(md[run.range].characters)
            var f = font
            var color = NSColor.labelColor
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.code) { f = mono; color = .secondaryLabelColor }
                if intent.contains(.stronglyEmphasized) { f = NSFontManager.shared.convert(f, toHaveTrait: .boldFontMask) }
                if intent.contains(.emphasized) { f = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask) }
            }
            out.append(NSAttributedString(string: text, attributes: [.font: f, .foregroundColor: color]))
        }
        return out
    }
}

// MARK: - 图表

/// 用 Swift Charts 把 ChartSpec 画成图片（插进文字里）。按内容、宽度和深浅色缓存。
@MainActor
enum ChartImage {
    private static var cache: [String: NSImage] = [:]

    static func render(_ spec: ChartSpec, width: CGFloat) -> NSImage? {
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let key = "\(spec.hashKey)|\(Int(width))|\(dark)"
        if let cached = cache[key] { return cached }
        let renderer = ImageRenderer(content: ChartCard(spec: spec)
            .frame(width: width)
            .environment(\.colorScheme, dark ? .dark : .light))
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
        guard let image = renderer.nsImage else { return nil }
        if cache.count > 40 { cache.removeAll() }
        cache[key] = image
        return image
    }
}

extension ChartSpec {
    var hashKey: String {
        "\(kind.rawValue)|\(horizontal)|\(title ?? "")|\(categories)|" + points.map { "\($0.series),\($0.category ?? ""),\($0.x ?? 0),\($0.y)" }.joined(separator: ";")
    }
}

private struct ChartCard: View {
    let spec: ChartSpec

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title = spec.title {
                Text(title).font(.system(size: 12, weight: .semibold))
            }
            chart
                .chartLegend(spec.seriesNames.count > 1 || spec.kind == .pie ? .visible : .hidden)
                .frame(height: height)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
    }

    private var height: CGFloat {
        switch spec.kind {
        case .pie: return 200
        case .radar: return 270
        case .bar where spec.horizontal: return min(360, max(140, CGFloat(spec.categories.count) * 26 + 30))
        default: return 190
        }
    }

    private var valueDomain: ClosedRange<Double>? {
        guard !spec.logScale else { return nil }
        guard spec.valueMin != nil || spec.valueMax != nil else { return nil }
        let values = spec.points.map(\.y)
        let lo = spec.valueMin ?? min(0, values.min() ?? 0)
        let hi = spec.valueMax ?? max(values.max() ?? 1, lo + 1)
        return lo < hi ? lo...hi : nil
    }

    @ViewBuilder private var chart: some View {
        switch spec.kind {
        case .bar: barChart
        case .line: lineChart
        case .radar: RadarChart(spec: spec)
        case .pie:
            Chart(Array(spec.points.enumerated()), id: \.offset) { _, p in
                SectorMark(angle: .value("Value", p.y), innerRadius: .ratio(0.5), angularInset: 1)
                    .foregroundStyle(by: .value("Category", p.category ?? ""))
            }
        case .scatter:
            Chart(Array(spec.points.enumerated()), id: \.offset) { _, p in
                PointMark(x: .value("X", p.x ?? 0), y: .value("Y", p.y))
                    .foregroundStyle(by: .value("Series", p.series))
            }
        }
    }

    /// 对数轴的起点：axis.min，没有就取最小值往下的 10 的整数次幂。柱子从这里画起（对数轴上没有 0）。
    private var logFloor: Double {
        if let m = spec.valueMin, m > 0 { return m }
        let smallest = spec.points.map(\.y).min() ?? 1
        return pow(10, floor(log10(smallest)))
    }

    private var logDomain: ClosedRange<Double> {
        let top = spec.points.map(\.y).max() ?? 10
        return logFloor...max(top * 1.5, logFloor * 10)
    }

    @ViewBuilder private var barChart: some View {
        let points = Array(spec.points.enumerated())
        let multi = spec.seriesNames.count > 1
        if spec.logScale {
            let floor = logFloor
            if spec.horizontal {
                Chart(points, id: \.offset) { _, p in
                    BarMark(xStart: .value("Value", floor), xEnd: .value("Value", p.y), y: .value("Category", p.category ?? ""))
                        .foregroundStyle(by: .value("Series", p.series))
                }
                .chartYScale(domain: spec.categories)
                .chartXScale(domain: logDomain, type: .log)
            } else {
                Chart(points, id: \.offset) { _, p in
                    BarMark(x: .value("Category", p.category ?? ""), yStart: .value("Value", floor), yEnd: .value("Value", p.y))
                        .foregroundStyle(by: .value("Series", p.series))
                }
                .chartXScale(domain: spec.categories)
                .chartYScale(domain: logDomain, type: .log)
            }
        } else if spec.horizontal {
            let base = Chart(points, id: \.offset) { _, p in
                BarMark(x: .value("Value", p.y), y: .value("Category", p.category ?? ""))
                    .foregroundStyle(by: .value("Series", p.series))
                    .position(by: .value("Series", multi ? p.series : ""))
            }
            .chartYScale(domain: spec.categories)
            if let d = valueDomain { base.chartXScale(domain: d) } else { base }
        } else {
            let base = Chart(points, id: \.offset) { _, p in
                BarMark(x: .value("Category", p.category ?? ""), y: .value("Value", p.y))
                    .foregroundStyle(by: .value("Series", p.series))
                    .position(by: .value("Series", multi ? p.series : ""))
            }
            .chartXScale(domain: spec.categories)
            if let d = valueDomain { base.chartYScale(domain: d) } else { base }
        }
    }

    @ViewBuilder private var lineChart: some View {
        let base = Chart(Array(spec.points.enumerated()), id: \.offset) { _, p in
            LineMark(x: .value("Category", p.category ?? ""), y: .value("Value", p.y))
                .foregroundStyle(by: .value("Series", p.series))
            PointMark(x: .value("Category", p.category ?? ""), y: .value("Value", p.y))
                .foregroundStyle(by: .value("Series", p.series))
                .symbolSize(18)
        }
        .chartXScale(domain: spec.categories)
        if spec.logScale { base.chartYScale(domain: logDomain, type: .log) }
        else if let d = valueDomain { base.chartYScale(domain: d) }
        else { base }
    }
}

/// 雷达图（Swift Charts 没有雷达图，用 Canvas 画）：同心多边形网格 + 每个系列一个半透明多边形 + 图例。
private struct RadarChart: View {
    let spec: ChartSpec
    private static let palette: [Color] = [.blue, .green, .orange, .purple, .red, .teal, .pink, .yellow]

    var body: some View {
        let names = spec.seriesNames
        VStack(spacing: 6) {
            Canvas { ctx, size in
                let n = spec.categories.count
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let radius = min(size.width, size.height) / 2 - 34
                func point(_ i: Int, _ ratio: Double) -> CGPoint {
                    let angle = -Double.pi / 2 + 2 * Double.pi * Double(i) / Double(n)
                    return CGPoint(x: center.x + cos(angle) * radius * ratio, y: center.y + sin(angle) * radius * ratio)
                }
                // 网格
                for level in 1...4 {
                    var path = Path()
                    for i in 0..<n { i == 0 ? path.move(to: point(i, Double(level) / 4)) : path.addLine(to: point(i, Double(level) / 4)) }
                    path.closeSubpath()
                    ctx.stroke(path, with: .color(.secondary.opacity(0.25)), lineWidth: 0.7)
                }
                for i in 0..<n {
                    var axis = Path()
                    axis.move(to: center)
                    axis.addLine(to: point(i, 1))
                    ctx.stroke(axis, with: .color(.secondary.opacity(0.25)), lineWidth: 0.7)
                    let label = ctx.resolve(Text(spec.categories[i]).font(.system(size: 10)).foregroundColor(.secondary))
                    let p = point(i, 1.16)
                    ctx.draw(label, at: p, anchor: .center)
                }
                // 各系列
                for (k, name) in names.enumerated() {
                    let color = Self.palette[k % Self.palette.count]
                    var path = Path()
                    for i in 0..<n {
                        let value = spec.points.first { $0.series == name && $0.category == spec.categories[i] }?.y ?? 0
                        let maxValue = i < spec.radarMax.count ? spec.radarMax[i] : 1
                        let p = point(i, min(max(value / maxValue, 0), 1))
                        i == 0 ? path.move(to: p) : path.addLine(to: p)
                    }
                    path.closeSubpath()
                    ctx.fill(path, with: .color(color.opacity(0.12)))
                    ctx.stroke(path, with: .color(color), lineWidth: 1.5)
                }
            }
            HStack(spacing: 10) {
                ForEach(Array(names.enumerated()), id: \.offset) { k, name in
                    HStack(spacing: 4) {
                        Circle().fill(Self.palette[k % Self.palette.count]).frame(width: 7, height: 7)
                        Text(name).font(.system(size: 10)).foregroundColor(.secondary)
                    }
                }
            }
        }
    }
}

// MARK: - 图片加载

/// 回答里的 https 图片：只有用户点击后才下载。
/// 不带 Cookie、不带凭据、不缓存到磁盘；只接受图片类型，最大 8 MB。
@MainActor
final class ChatImageLoader {
    static let shared = ChatImageLoader()
    static let didChange = Notification.Name("ChatImageLoader.didChange")
    static let maxBytes = 8 * 1024 * 1024

    enum State { case loading, loaded(NSImage), failed(String) }

    private var states: [URL: State] = [:]
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config)
    }()

    func state(_ url: URL) -> State? { states[url] }

    func load(_ url: URL) {
        if case .loading = states[url] { return }
        if case .loaded = states[url] { return }
        guard url.scheme == "https" else { return }
        states[url] = .loading
        NotificationCenter.default.post(name: Self.didChange, object: nil)
        // 在主线程上读写 states（下载本身在后台进行）：否则后台写字典、主线程读字典会数据竞争导致崩溃
        Task { @MainActor in
            let result: State
            do {
                var request = URLRequest(url: url)
                request.setValue("image/*", forHTTPHeaderField: "Accept")
                let (data, response) = try await session.data(for: request)
                let http = response as? HTTPURLResponse
                if let http, !(200..<300).contains(http.statusCode) {
                    result = .failed("HTTP \(http.statusCode)")
                } else if response.url?.scheme != "https" {
                    result = .failed(L("只支持 https"))
                } else if !(response.mimeType ?? "").hasPrefix("image/") {
                    result = .failed(L("不是图片"))
                } else if data.count > Self.maxBytes {
                    result = .failed(L("图片太大"))
                } else if let image = NSImage(data: data) {
                    result = .loaded(image)
                } else {
                    result = .failed(L("不是图片"))
                }
            } catch {
                result = .failed(error.localizedDescription)
            }
            states[url] = result
            NotificationCenter.default.post(name: Self.didChange, object: nil)
        }
    }
}

/// 圆角的段落底色（聊天气泡、原文卡片、代码块）。NSTextBlock 自带的底色是直角，这里自己画。
final class RoundedTextBlock: NSTextBlock {
    static let radius: CGFloat = 10

    override func drawBackground(withFrame frameRect: NSRect, in controlView: NSView,
                                 characterRange charRange: NSRange, layoutManager: NSLayoutManager) {
        guard let color = backgroundColor else { return }
        // frameRect 含外边距：去掉外边距才是卡片本身（百分比的外边距按容器宽度换算成点）
        let containerWidth = layoutManager.textContainers.first?.size.width ?? frameRect.width
        func margin(_ edge: NSRectEdge) -> CGFloat {
            let v = width(for: .margin, edge: edge)
            return widthValueType(for: .margin, edge: edge) == .percentageValueType ? v / 100 * containerWidth : v
        }
        let rect = NSRect(x: frameRect.minX + margin(.minX), y: frameRect.minY + margin(.minY),
                          width: frameRect.width - margin(.minX) - margin(.maxX),
                          height: frameRect.height - margin(.minY) - margin(.maxY))
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: Self.radius, yRadius: Self.radius).fill()
    }

    /// 一个带圆角底色的段落样式（同一个 block 实例覆盖的连续段落画成一张卡片）。
    /// bubble：靠右的气泡（左边空出 leftMargin 点，正文宽 contentWidth 点）；nil 表示占满整行。
    static func paragraph(color: NSColor, padding: CGFloat, horizontal: CGFloat = 14,
                          base: NSParagraphStyle = .default,
                          bubble: (leftMargin: CGFloat, contentWidth: CGFloat)? = nil) -> NSParagraphStyle {
        let tb = RoundedTextBlock()
        tb.backgroundColor = color
        if let bubble {
            tb.setWidth(bubble.leftMargin, type: .absoluteValueType, for: .margin, edge: .minX)
            tb.setContentWidth(bubble.contentWidth, type: .absoluteValueType)
        } else {
            tb.setContentWidth(100, type: .percentageValueType)
        }
        tb.setWidth(padding, type: .absoluteValueType, for: .padding)
        tb.setWidth(horizontal, type: .absoluteValueType, for: .padding, edge: .minX)
        tb.setWidth(horizontal, type: .absoluteValueType, for: .padding, edge: .maxX)
        let style = base.mutableCopy() as! NSMutableParagraphStyle
        style.textBlocks = [tb]
        style.paragraphSpacing = 2
        return style
    }

    /// 给整段文字设行距，但保留已有的卡片（textBlocks）。
    static func applyLineSpacing(_ base: NSParagraphStyle, to out: NSMutableAttributedString) {
        let all = NSRange(location: 0, length: out.length)
        var ranges: [(NSRange, NSParagraphStyle)] = []
        out.enumerateAttribute(.paragraphStyle, in: all) { value, range, _ in
            if let existing = value as? NSParagraphStyle, !existing.textBlocks.isEmpty {
                let merged = base.mutableCopy() as! NSMutableParagraphStyle
                merged.textBlocks = existing.textBlocks
                merged.paragraphSpacing = existing.paragraphSpacing
                ranges.append((range, merged))
            } else {
                ranges.append((range, base))
            }
        }
        for (range, style) in ranges { out.addAttribute(.paragraphStyle, value: style, range: range) }
    }
}
