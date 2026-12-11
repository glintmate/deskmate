import AppKit
import Charts
import SoketCore
import SwiftUI

/// 放大查看图表：单独的可缩放窗口，图表可以交互——
/// 鼠标悬停显示数值（柱状/折线按类目、饼图按扇区、散点和雷达按最近的点），点图例显示/隐藏系列，可复制成图片。
/// 和对话里的图一样只用 Swift Charts 画，不跑任何脚本。
@MainActor
final class ChartViewerController: NSWindowController, NSWindowDelegate {
    private static var open: [ChartViewerController] = []

    static func show(_ spec: ChartSpec) {
        let controller = ChartViewerController(spec: spec)
        open.append(controller)
        if let window = controller.window {
            window.center()
            AppWindows.didShow(window)
            window.makeKeyAndOrderFront(nil)
        }
    }

    private init(spec: ChartSpec) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 560),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: true)
        window.title = spec.title ?? L("图表")
        window.minSize = NSSize(width: 480, height: 340)
        window.isReleasedWhenClosed = false
        // 翻译弹窗在 popUpMenu 层；从弹窗里打开时也要能盖在它上面
        window.level = .popUpMenu
        super.init(window: window)
        window.delegate = self
        window.contentView = NSHostingView(rootView: ChartViewer(spec: spec, close: { [weak window] in window?.close() }))
    }

    required init?(coder: NSCoder) { fatalError() }

    func windowWillClose(_ notification: Notification) {
        Self.open.removeAll { $0 === self }
    }
}

/// 图表配色：系列（饼图是类目）按顺序取色，隐藏某个系列时其它系列颜色不变。
enum ChartPalette {
    static let colors: [Color] = [.blue, .green, .orange, .purple, .red, .teal, .pink, .yellow, .indigo, .brown]
    static func color(_ index: Int) -> Color { colors[index % colors.count] }
}

private struct ChartViewer: View {
    let spec: ChartSpec
    let close: () -> Void
    @State private var hidden: Set<String> = []
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                if let title = spec.title {
                    Text(title).font(.system(size: 15, weight: .semibold))
                }
                Spacer()
                Text(L("悬停查看数值 · 点击图例显示/隐藏"))
                    .font(.system(size: 11)).foregroundColor(.secondary)
                Button(copied ? L("已复制 ✓") : L("复制图片")) { copyImage() }
                    .controlSize(.small)
            }
            InteractiveChart(spec: spec, hidden: hidden)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            LegendBar(names: legendNames, hidden: $hidden)
        }
        .padding(18)
        .onExitCommand(perform: close)
    }

    private var legendNames: [String] { spec.kind == .pie ? spec.categories : spec.seriesNames }

    /// 按当前显示（隐藏的系列不画）复制成 PNG 图片。
    private func copyImage() {
        let renderer = ImageRenderer(content: InteractiveChart(spec: spec, hidden: hidden)
            .frame(width: 900, height: 520).padding(16).background(Color(nsColor: .windowBackgroundColor)))
        renderer.scale = 2
        guard let image = renderer.nsImage else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }
}

/// 图例：点一下隐藏 / 显示（至少留一个）。
private struct LegendBar: View {
    let names: [String]
    @Binding var hidden: Set<String>

    var body: some View {
        if names.count > 1 {
            HStack(spacing: 14) {
                ForEach(Array(names.enumerated()), id: \.offset) { i, name in
                    let off = hidden.contains(name)
                    Button {
                        if off { hidden.remove(name) } else if hidden.count < names.count - 1 { hidden.insert(name) }
                    } label: {
                        HStack(spacing: 5) {
                            Circle().fill(off ? Color.secondary.opacity(0.3) : ChartPalette.color(i)).frame(width: 9, height: 9)
                            Text(name).font(.system(size: 12)).foregroundColor(off ? .secondary : .primary).strikethrough(off)
                        }
                    }
                    .buttonStyle(.plain)
                    .help(off ? L("显示") : L("隐藏"))
                }
            }
        }
    }
}

/// 一行提示：系列颜色点 + 名字 + 数值。
private struct TooltipView: View {
    let title: String?
    let rows: [(name: String, value: Double, color: Color)]

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let title { Text(title).font(.system(size: 11, weight: .semibold)) }
            ForEach(Array(rows.enumerated()), id: \.offset) { _, r in
                HStack(spacing: 5) {
                    Circle().fill(r.color).frame(width: 7, height: 7)
                    Text(r.name).font(.system(size: 11)).foregroundColor(.secondary)
                    Spacer(minLength: 8)
                    Text(format(r.value)).font(.system(size: 11, weight: .medium)).monospacedDigit()
                }
            }
        }
        .padding(8)
        .frame(minWidth: 120)
        .background(RoundedRectangle(cornerRadius: 6).fill(.regularMaterial).shadow(radius: 2))
    }
}

func format(_ v: Double) -> String {
    v == v.rounded() && abs(v) < 1e12 ? String(Int(v)) : String(format: "%.2f", v)
}

private struct InteractiveChart: View {
    let spec: ChartSpec
    let hidden: Set<String>
    @State private var selectedCategory: String?
    @State private var selectedAngle: Double?
    @State private var hovered: ChartSpec.Point?

    private var legendDomain: [String] { spec.kind == .pie ? spec.categories : spec.seriesNames }
    private var colorRange: [Color] { legendDomain.indices.map(ChartPalette.color) }
    private func color(of name: String) -> Color { ChartPalette.color(legendDomain.firstIndex(of: name) ?? 0) }

    private var visible: [(offset: Int, element: ChartSpec.Point)] {
        Array(spec.points.enumerated()).filter { _, p in
            !hidden.contains(spec.kind == .pie ? (p.category ?? "") : p.series)
        }
    }
    private var multi: Bool { spec.seriesNames.count > 1 }

    var body: some View {
        switch spec.kind {
        case .bar: bar
        case .line: line
        case .pie: pie
        case .scatter: scatter
        case .radar: InteractiveRadar(spec: spec, hidden: hidden)
        }
    }

    /// 某个类目下各系列的数值（悬停提示用）。
    private func rows(at category: String) -> [(name: String, value: Double, color: Color)] {
        visible.map(\.element).filter { $0.category == category }.map { ($0.series, $0.y, color(of: $0.series)) }
    }

    private var logFloor: Double {
        if let m = spec.valueMin, m > 0 { return m }
        return pow(10, floor(log10(spec.points.map(\.y).min() ?? 1)))
    }

    // MARK: 柱状图

    @ViewBuilder private var bar: some View {
        let floor = spec.logScale ? logFloor : 0
        if spec.horizontal {
            Chart {
                ForEach(visible, id: \.offset) { _, p in
                    BarMark(xStart: .value("Value", floor), xEnd: .value("Value", p.y), y: .value("Category", p.category ?? ""))
                        .foregroundStyle(by: .value("Series", p.series))
                        .position(by: .value("Series", multi ? p.series : ""))
                        .opacity(selectedCategory == nil || selectedCategory == p.category ? 1 : 0.35)
                }
                if let c = selectedCategory {
                    RuleMark(y: .value("Category", c))
                        .foregroundStyle(Color.clear)
                        .annotation(position: .trailing, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                            TooltipView(title: c, rows: rows(at: c))
                        }
                }
            }
            .chartForegroundStyleScale(domain: legendDomain, range: colorRange)
            .chartLegend(.hidden)
            .chartYScale(domain: spec.categories)
            .chartYSelection(value: $selectedCategory)
            .modifier(ValueScale(spec: spec, axis: .x, floor: floor))
        } else {
            Chart {
                ForEach(visible, id: \.offset) { _, p in
                    BarMark(x: .value("Category", p.category ?? ""), yStart: .value("Value", floor), yEnd: .value("Value", p.y))
                        .foregroundStyle(by: .value("Series", p.series))
                        .position(by: .value("Series", multi ? p.series : ""))
                        .opacity(selectedCategory == nil || selectedCategory == p.category ? 1 : 0.35)
                }
                if let c = selectedCategory {
                    RuleMark(x: .value("Category", c))
                        .foregroundStyle(Color.clear)
                        .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                            TooltipView(title: c, rows: rows(at: c))
                        }
                }
            }
            .chartForegroundStyleScale(domain: legendDomain, range: colorRange)
            .chartLegend(.hidden)
            .chartXScale(domain: spec.categories)
            .chartXSelection(value: $selectedCategory)
            .modifier(ValueScale(spec: spec, axis: .y, floor: floor))
        }
    }

    // MARK: 折线图

    private var line: some View {
        Chart {
            ForEach(visible, id: \.offset) { _, p in
                LineMark(x: .value("Category", p.category ?? ""), y: .value("Value", p.y))
                    .foregroundStyle(by: .value("Series", p.series))
                PointMark(x: .value("Category", p.category ?? ""), y: .value("Value", p.y))
                    .foregroundStyle(by: .value("Series", p.series))
                    .symbolSize(selectedCategory == p.category ? 80 : 24)
            }
            if let c = selectedCategory {
                RuleMark(x: .value("Category", c))
                    .foregroundStyle(Color.secondary.opacity(0.35))
                    .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                        TooltipView(title: c, rows: rows(at: c))
                    }
            }
        }
        .chartForegroundStyleScale(domain: legendDomain, range: colorRange)
        .chartLegend(.hidden)
        .chartXScale(domain: spec.categories)
        .chartXSelection(value: $selectedCategory)
        .modifier(ValueScale(spec: spec, axis: .y, floor: spec.logScale ? logFloor : 0))
    }

    // MARK: 饼图

    private var selectedSlice: ChartSpec.Point? {
        guard let angle = selectedAngle else { return nil }
        var sum = 0.0
        for (_, p) in visible {
            sum += p.y
            if angle <= sum { return p }
        }
        return nil
    }

    private var pie: some View {
        let total = visible.reduce(0) { $0 + $1.element.y }
        let picked = selectedSlice
        return ZStack {
            Chart {
                ForEach(visible, id: \.offset) { _, p in
                    SectorMark(angle: .value("Value", p.y), innerRadius: .ratio(0.55),
                               outerRadius: .ratio(picked?.category == p.category ? 1 : 0.94), angularInset: 1.5)
                        .foregroundStyle(by: .value("Category", p.category ?? ""))
                        .opacity(picked == nil || picked?.category == p.category ? 1 : 0.4)
                }
            }
            .chartForegroundStyleScale(domain: legendDomain, range: colorRange)
            .chartLegend(.hidden)
            .chartAngleSelection(value: $selectedAngle)
            VStack(spacing: 2) {
                if let p = picked {
                    Text(p.category ?? "").font(.system(size: 13, weight: .semibold))
                    Text(format(p.y)).font(.system(size: 20, weight: .bold)).monospacedDigit()
                    Text(String(format: "%.1f%%", total > 0 ? p.y / total * 100 : 0)).font(.system(size: 12)).foregroundColor(.secondary)
                } else {
                    Text(L("合计")).font(.system(size: 12)).foregroundColor(.secondary)
                    Text(format(total)).font(.system(size: 20, weight: .bold)).monospacedDigit()
                }
            }
            .allowsHitTesting(false)
        }
    }

    // MARK: 散点图

    private var scatter: some View {
        Chart {
            ForEach(visible, id: \.offset) { _, p in
                PointMark(x: .value("X", p.x ?? 0), y: .value("Y", p.y))
                    .foregroundStyle(by: .value("Series", p.series))
                    .symbolSize(hovered == p ? 120 : 40)
            }
            if let h = hovered {
                PointMark(x: .value("X", h.x ?? 0), y: .value("Y", h.y))
                    .foregroundStyle(Color.clear)
                    .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                        TooltipView(title: h.series, rows: [("x", h.x ?? 0, color(of: h.series)), ("y", h.y, color(of: h.series))])
                    }
            }
        }
        .chartForegroundStyleScale(domain: legendDomain, range: colorRange)
        .chartLegend(.hidden)
        .chartOverlay { proxy in
            GeometryReader { geo in
                Rectangle().fill(Color.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        guard case .active(let location) = phase, let frame = proxy.plotFrame else { hovered = nil; return }
                        let origin = geo[frame].origin
                        // 找离鼠标最近的点（20 点以内）
                        var best: (ChartSpec.Point, CGFloat)?
                        for (_, p) in visible {
                            guard let pos = proxy.position(for: (p.x ?? 0, p.y)) else { continue }
                            let d = hypot(pos.x + origin.x - location.x, pos.y + origin.y - location.y)
                            if d < 20, d < (best?.1 ?? .infinity) { best = (p, d) }
                        }
                        hovered = best?.0
                    }
            }
        }
    }
}

/// 数值轴：对数轴 / 最小最大值。
private struct ValueScale: ViewModifier {
    enum Axis { case x, y }
    let spec: ChartSpec
    let axis: Axis
    let floor: Double

    func body(content: Content) -> some View {
        let values = spec.points.map(\.y)
        if spec.logScale {
            let domain = floor...max((values.max() ?? 10) * 1.5, floor * 10)
            if axis == .x { content.chartXScale(domain: domain, type: .log) } else { content.chartYScale(domain: domain, type: .log) }
        } else if spec.valueMin != nil || spec.valueMax != nil {
            let lo = spec.valueMin ?? min(0, values.min() ?? 0)
            let hi = max(spec.valueMax ?? (values.max() ?? 1), lo + 1)
            if axis == .x { content.chartXScale(domain: lo...hi) } else { content.chartYScale(domain: lo...hi) }
        } else {
            content
        }
    }
}

/// 可交互的雷达图：悬停最近的顶点显示数值，系列可在图例里隐藏。
private struct InteractiveRadar: View {
    let spec: ChartSpec
    let hidden: Set<String>
    @State private var hover: (series: String, index: Int)?

    private func geometry(_ size: CGSize) -> (center: CGPoint, radius: CGFloat) {
        (CGPoint(x: size.width / 2, y: size.height / 2), min(size.width, size.height) / 2 - 44)
    }

    private func point(_ i: Int, _ ratio: Double, _ size: CGSize) -> CGPoint {
        let (center, radius) = geometry(size)
        let n = spec.categories.count
        let angle = -Double.pi / 2 + 2 * Double.pi * Double(i) / Double(n)
        return CGPoint(x: center.x + cos(angle) * radius * ratio, y: center.y + sin(angle) * radius * ratio)
    }

    private func value(_ series: String, _ i: Int) -> Double {
        spec.points.first { $0.series == series && $0.category == spec.categories[i] }?.y ?? 0
    }

    private func ratio(_ series: String, _ i: Int) -> Double {
        let maxValue = i < spec.radarMax.count ? spec.radarMax[i] : 1
        return min(max(value(series, i) / maxValue, 0), 1)
    }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let names = spec.seriesNames
            ZStack(alignment: .topLeading) {
                Canvas { ctx, size in
                    let n = spec.categories.count
                    for level in 1...5 {
                        var path = Path()
                        for i in 0..<n {
                            let p = point(i, Double(level) / 5, size)
                            i == 0 ? path.move(to: p) : path.addLine(to: p)
                        }
                        path.closeSubpath()
                        ctx.stroke(path, with: .color(.secondary.opacity(0.22)), lineWidth: 0.8)
                    }
                    for i in 0..<n {
                        var axis = Path()
                        axis.move(to: geometry(size).center)
                        axis.addLine(to: point(i, 1, size))
                        ctx.stroke(axis, with: .color(.secondary.opacity(0.22)), lineWidth: 0.8)
                        ctx.draw(Text(spec.categories[i]).font(.system(size: 12)).foregroundColor(.secondary),
                                 at: point(i, 1.14, size), anchor: .center)
                    }
                    for (k, name) in names.enumerated() where !hidden.contains(name) {
                        let color = ChartPalette.color(k)
                        let focused = hover == nil || hover?.series == name
                        var path = Path()
                        for i in 0..<n {
                            let p = point(i, ratio(name, i), size)
                            i == 0 ? path.move(to: p) : path.addLine(to: p)
                        }
                        path.closeSubpath()
                        ctx.fill(path, with: .color(color.opacity(focused ? 0.16 : 0.04)))
                        ctx.stroke(path, with: .color(color.opacity(focused ? 1 : 0.3)), lineWidth: focused && hover != nil ? 2.5 : 1.6)
                    }
                    if let h = hover, let k = names.firstIndex(of: h.series) {
                        let p = point(h.index, ratio(h.series, h.index), size)
                        ctx.fill(Path(ellipseIn: CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10)), with: .color(ChartPalette.color(k)))
                    }
                }
                if let h = hover, let k = names.firstIndex(of: h.series) {
                    let p = point(h.index, ratio(h.series, h.index), size)
                    TooltipView(title: spec.categories[h.index], rows: [(h.series, value(h.series, h.index), ChartPalette.color(k))])
                        .fixedSize()
                        .offset(x: min(p.x + 12, size.width - 170), y: max(p.y - 60, 0))
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                guard case .active(let location) = phase else { hover = nil; return }
                var best: ((String, Int), CGFloat)?
                for name in names where !hidden.contains(name) {
                    for i in spec.categories.indices {
                        let p = point(i, ratio(name, i), size)
                        let d = hypot(p.x - location.x, p.y - location.y)
                        if d < 18, d < (best?.1 ?? .infinity) { best = ((name, i), d) }
                    }
                }
                hover = best.map { (series: $0.0.0, index: $0.0.1) }
            }
        }
    }
}
