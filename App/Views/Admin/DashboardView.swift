import Charts
import JMAP
import KeelAdmin
import SwiftUI

/// Stalwart's dashboards (enterprise), drawn from the schema: numbers in
/// two columns, charts across. The page is picked from the title menu; the
/// period and the node from the menu at the top right. Stored numbers come
/// from the metrics history, live ones (marked with a green dot) from a
/// stream kept open while the page shows.
struct DashboardView: View {
    let model: AdminModel

    @AppStorage("dashboardId") private var dashboardId = "overview"
    @AppStorage("dashboardPeriod") private var period = MetricPeriod.day
    @State private var nodeId: Int?
    @State private var nodes: [Int] = []
    @State private var history: [MetricSample] = []
    @State private var window = MetricPeriod.day.window(endingAt: Date())
    @State private var historyError: String?
    @State private var loadedHistory = false
    @State private var loadedScope: String?
    @State private var live: [String: MetricSample] = [:]
    @State private var liveError: String?
    @State private var reload = 0
    @State private var detail: DashboardItem?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize

    private var access: AdminAccess? { model.access }

    /// The pages with something this account may see.
    private var dashboards: [Dashboard] {
        guard let access else { return [] }
        return access.schema.dashboards.compactMap { dashboard in
            var dashboard = dashboard
            dashboard.items = dashboard.items.filter(shows)
            return dashboard.items.isEmpty ? nil : dashboard
        }
    }

    private func shows(_ item: DashboardItem) -> Bool {
        guard let access else { return false }
        if item.kind == .stat && item.source == .live { return access.readsLiveMetrics }
        return access.readsMetricHistory
    }

    private var dashboard: Dashboard? {
        dashboards.first { $0.id == dashboardId } ?? dashboards.first
    }

    var body: some View {
        ScrollView {
            if let dashboard {
                VStack(alignment: .leading, spacing: 12) {
                    notices
                    ForEach(Array(runs(dashboard.items).enumerated()), id: \.offset) { _, run in
                        if run.first?.kind == .stat {
                            LazyVGrid(columns: columns, spacing: 12) {
                                ForEach(run, id: \.self) { item in
                                    Button {
                                        detail = item
                                    } label: {
                                        StatTile(item: item, value: value(item), change: change(item),
                                            sparkline: sparkline(item), currentNode: marksCurrentNode(item))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        } else {
                            ForEach(run, id: \.self) { item in
                                tile(item)
                            }
                        }
                    }
                }
                .padding(16)
            } else {
                ContentUnavailableView(
                    "没有可看的仪表盘", systemImage: "chart.bar.xaxis",
                    description: Text("要有查看指标的权限。"))
                    .inUpperThird()
            }
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(dashboard?.label ?? String(localized: "仪表盘"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarTitleMenu { titleMenu }
        .toolbar {
            if access?.readsMetricHistory == true {
                ToolbarItem(placement: .topBarTrailing) { periodMenu }
            }
        }
        .refreshable { reload += 1 }
        .task(id: historyKey) { await loadHistory() }
        .task(id: liveKey) { await followLive() }
        .sheet(item: $detail) { item in
            StatDetailSheet(item: item, value: value(item), change: change(item), period: period, live: item.source == .live)
                .presentationDetents([.medium])
        }
    }

    // MARK: Layout

    /// Two across on a phone, more on an iPad; one at the largest text sizes.
    private var columns: [GridItem] {
        typeSize.isAccessibilitySize
            ? [GridItem(.flexible())] : [GridItem(.adaptive(minimum: 150), spacing: 12)]
    }

    /// Numbers next to each other go in one grid; everything else on its own.
    private func runs(_ items: [DashboardItem]) -> [[DashboardItem]] {
        var runs: [[DashboardItem]] = []
        for item in items {
            if item.kind == .stat, runs.last?.last?.kind == .stat {
                runs[runs.count - 1].append(item)
            } else {
                runs.append([item])
            }
        }
        return runs
    }

    @ViewBuilder
    private func tile(_ item: DashboardItem) -> some View {
        switch item.kind {
        case .chart:
            ChartTile(item: item, samples: history, window: window, period: period)
        case .headline:
            HeadlineTile(item: item, ratio: MetricMath.ratio(item, history))
        case .ranking:
            RankingTile(item: item, rows: MetricMath.ranking(item, history))
        case .stat:
            EmptyView()
        }
    }

    @ViewBuilder
    private var notices: some View {
        if let historyError {
            NoticeRow(color: .red, text: historyError)
        }
        if let liveError {
            NoticeRow(color: .red, text: liveError)
        }
        if loadedHistory, historyError == nil, history.isEmpty, access?.readsMetricHistory == true {
            VStack(alignment: .leading, spacing: 8) {
                NoticeRow(color: .blue, text: String(localized: "这段时间没有记下的数据。指标要在“指标存储”里开启才会记录。"))
                if let access, access.isVisible("x:MetricsStore") {
                    NavigationLink("打开指标存储设置") {
                        AdminPageView(model: model, viewName: "x:MetricsStore", title: String(localized: "指标存储"))
                    }
                    .font(.subheadline)
                }
            }
        }
    }

    // MARK: Menus

    /// The pages grouped by what they are about; ones Keel doesn't know go last.
    private static let groups: [(title: String, ids: [String])] = [
        (String(localized: "收发"), ["overview", "delivery", "network"]),
        (String(localized: "安全"), ["security", "authentication", "encryption"]),
        (String(localized: "系统"), ["performance", "storage", "search-index", "tasks", "cache"]),
    ]

    @ViewBuilder
    private var titleMenu: some View {
        let known = Set(Self.groups.flatMap(\.ids))
        ForEach(Self.groups, id: \.title) { group in
            let pages = dashboards.filter { group.ids.contains($0.id) }
            if !pages.isEmpty {
                Section(group.title) {
                    ForEach(pages) { page in pageButton(page) }
                }
            }
        }
        let others = dashboards.filter { !known.contains($0.id) }
        if !others.isEmpty {
            Section("其他") {
                ForEach(others) { page in pageButton(page) }
            }
        }
    }

    private func pageButton(_ page: Dashboard) -> some View {
        Button {
            dashboardId = page.id
        } label: {
            if page.id == dashboard?.id {
                Label(page.label, systemImage: "checkmark")
            } else {
                Text(page.label)
            }
        }
    }

    private var periodMenu: some View {
        Menu {
            Picker("时间", selection: $period) {
                ForEach(MetricPeriod.allCases) { Text("最近 \($0.title)").tag($0) }
            }
            if nodes.count > 1 || nodeId != nil {
                Picker("节点", selection: $nodeId) {
                    Text("全部节点").tag(Int?.none)
                    ForEach(nodes, id: \.self) { Text("节点 \($0)").tag(Int?.some($0)) }
                }
            }
        } label: {
            Text(period.title).monospacedDigit()
        }
    }

    // MARK: Numbers

    private func value(_ item: DashboardItem) -> Double? {
        item.source == .live
            ? MetricMath.value(item.target, item.target.metrics.compactMap { live[$0] })
            : MetricMath.value(item.target, history)
    }

    private func change(_ item: DashboardItem) -> Double? {
        guard item.delta, item.source == .history else { return nil }
        return MetricMath.change(item.target, history, window: window)
    }

    private func sparkline(_ item: DashboardItem) -> [Double]? {
        guard item.sparkline, item.source == .history, !history.isEmpty else { return nil }
        return MetricMath.buckets(item.target, history, window: window, count: MetricMath.sparklineBuckets)
            .map { $0 ?? 0 }
    }

    /// A live per-node number comes from whichever node answers; with
    /// several nodes, say so.
    private func marksCurrentNode(_ item: DashboardItem) -> Bool {
        item.source == .live && item.target.scope == .node && nodes.count > 1
    }

    // MARK: Loading

    /// What the history is of: the page, the period and the node.
    private var historyScope: String {
        "\(dashboard?.id ?? "")|\(period.rawValue)|\(nodeId.map(String.init) ?? "all")"
    }

    private var historyKey: String { "\(historyScope)|\(reload)" }

    private func loadHistory() async {
        guard let dashboard, access?.readsMetricHistory == true else { return }
        // Another page, period or node: what showed was for the old one.
        // A refresh of the same keeps it until the new numbers come.
        let scope = historyScope
        if scope != loadedScope {
            history = []
            loadedHistory = false
            historyError = nil
            loadedScope = scope
        }
        let metrics = dashboard.items.reduce(into: Set<String>()) { $0.formUnion($1.historyMetrics) }
        // Readings are on the hour: the window ends at the next one, so
        // each bucket holds whole hours.
        let now = Date()
        let hour = Calendar.current.dateInterval(of: .hour, for: now)?.end ?? now
        let window = period.window(endingAt: hour)
        do {
            let samples = try await model.service.metricHistory(metrics, window: window, nodeId: nodeId)
            guard !Task.isCancelled else { return }
            self.window = window
            history = samples
            if nodeId == nil {
                nodes = Array(Set(samples.map(\.nodeId))).sorted()
            }
            historyError = nil
            loadedHistory = true
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            historyError = Self.describe(error, what: String(localized: "历史数据"))
        }
    }

    private var liveKey: String {
        "\(dashboard?.id ?? "")|\(scenePhase == .active)"
    }

    /// Kept open while the page shows and the app is in front; tries again
    /// a while after it drops.
    private func followLive() async {
        live = [:]
        liveError = nil
        guard scenePhase == .active, let dashboard, access?.readsLiveMetrics == true else { return }
        let metrics = dashboard.items.reduce(into: Set<String>()) { $0.formUnion($1.liveMetrics) }
        guard !metrics.isEmpty else { return }
        while !Task.isCancelled {
            do {
                for try await batch in try await model.service.liveMetrics(metrics) {
                    for sample in batch { live[sample.metric] = sample }
                    liveError = nil
                }
            } catch {
                guard !Task.isCancelled else { return }
                liveError = Self.describe(error, what: String(localized: "实时数据"))
                // Refused: asking again won't help, and failed sign-ins
                // can get the address banned.
                switch error {
                case JMAPError.http(403, _), JMAPError.unauthorized: return
                default: break
                }
            }
            try? await Task.sleep(for: .seconds(15))
        }
    }

    static func describe(_ error: Error, what: String) -> String {
        switch error {
        case JMAPError.http(403, _), JMAPError.unauthorized:
            return String(localized: "这个账号不能看\(what)。")
        case JMAPError.http(404, _):
            return String(localized: "服务器没有开放\(what)，可能是反向代理没放行 /api/live/。")
        default:
            return String(localized: "\(what)读不出来：\(error.localizedDescription)")
        }
    }
}

// MARK: Formatting

enum MetricText {
    static func format(_ value: Double?, _ format: MetricFormat) -> String {
        guard let value, value.isFinite else { return "—" }
        switch format {
        case .number:
            if abs(value) >= 10_000 {
                return value.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)))
            }
            return value.formatted(.number.precision(.fractionLength(0...(value.rounded() == value ? 0 : 1))))
        case .bytes:
            return ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .memory)
        case .duration:
            return TraceValue.duration(value)
        case .percent:
            return value.formatted(.percent.precision(.fractionLength(0...1)))
        }
    }

    /// "+12.5%", "−3%".
    static func change(_ percent: Double) -> String {
        let magnitude = abs(percent).formatted(.number.precision(.fractionLength(0...1)))
        return percent > 0 ? "+\(magnitude)%" : percent < 0 ? "−\(magnitude)%" : "0%"
    }

    /// Green for better, red for worse; grey when neither.
    static func color(_ percent: Double, _ polarity: DashboardItem.Polarity) -> Color {
        guard percent != 0, polarity != .neutral else { return .secondary }
        return (percent > 0) == (polarity == .higherIsBetter) ? .green : .red
    }
}

// MARK: Tiles

private struct NoticeRow: View {
    let color: Color
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(text).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

private struct TileBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

private struct StatTile: View {
    let item: DashboardItem
    let value: Double?
    let change: Double?
    let sparkline: [Double]?
    let currentNode: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(item.title)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                if item.source == .live {
                    Circle().fill(.green).frame(width: 6, height: 6)
                        .accessibilityLabel("实时")
                }
            }
            Text(MetricText.format(value, item.format))
                .font(.system(size: 26, weight: .bold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            HStack(spacing: 6) {
                if let change {
                    Text(MetricText.change(change))
                        .font(.footnote.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(MetricText.color(change, item.polarity))
                }
                if currentNode {
                    Text("当前节点").font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let sparkline, sparkline.contains(where: { $0 != 0 }) {
                Chart(Array(sparkline.enumerated()), id: \.offset) { point in
                    LineMark(x: .value("时间", point.offset), y: .value("值", point.element))
                        .interpolationMethod(.monotone)
                        .foregroundStyle(Color.accentColor)
                }
                .chartXAxis(.hidden)
                .chartYAxis(.hidden)
                .frame(height: 28)
                .accessibilityHidden(true)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .modifier(TileBackground())
        .accessibilityElement(children: .combine)
    }
}

private struct ChartTile: View {
    let item: DashboardItem
    let samples: [MetricSample]
    let window: ClosedRange<Date>
    let period: MetricPeriod
    @State private var selected: Date?

    struct Point: Identifiable {
        let series: String
        let date: Date
        let value: Double?
        var id: String { "\(series)|\(date.timeIntervalSince1970)" }
    }

    private var points: [Point] {
        let dates = MetricMath.bucketDates(window: window, count: period.buckets)
        return item.series.flatMap { series in
            let values = MetricMath.chartBuckets(
                series.target, samples, window: window, count: period.buckets, stacked: item.stacked)
            return zip(dates, values).map { Point(series: series.label, date: $0, value: $1) }
        }
    }

    /// The accent at falling strengths, one per line.
    private var colors: [Color] {
        let strengths = [1.0, 0.75, 0.5, 0.28]
        return item.series.indices.map { Color.accentColor.opacity(strengths[$0 % strengths.count]) }
    }

    /// The bucket nearest the finger, with each line's value, out of the
    /// points already worked out.
    private func selection(in points: [Point]) -> (date: Date, values: [(String, Double?)])? {
        guard let selected else { return nil }
        let dates = MetricMath.bucketDates(window: window, count: period.buckets)
        guard let date = dates.min(by: { abs($0.timeIntervalSince(selected)) < abs($1.timeIntervalSince(selected)) })
        else { return nil }
        let values = points.filter { $0.date == date }.map { ($0.series, $0.value) }
        return (date, values)
    }

    var body: some View {
        let points = self.points
        let picked = selection(in: points)
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.subheadline.weight(.semibold))
                if let picked {
                    Text(caption(picked))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                } else if let description = item.description {
                    Text(description).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Chart(points.filter { $0.value != nil }) { point in
                switch item.chartKind {
                case .bar:
                    // As wide as its bucket (three hours over a week), not a calendar unit.
                    BarMark(
                        xStart: .value("开始", point.date.addingTimeInterval(-bucketWidth / 2)),
                        xEnd: .value("结束", point.date.addingTimeInterval(bucketWidth / 2)),
                        y: .value("值", point.value ?? 0)
                    )
                    .foregroundStyle(by: .value("系列", point.series))
                case .area:
                    AreaMark(
                        x: .value("时间", point.date), y: .value("值", point.value ?? 0),
                        stacking: item.stacked ? .standard : .unstacked
                    )
                    .foregroundStyle(by: .value("系列", point.series))
                    .interpolationMethod(.monotone)
                case .line:
                    LineMark(x: .value("时间", point.date), y: .value("值", point.value ?? 0))
                        .foregroundStyle(by: .value("系列", point.series))
                        .interpolationMethod(.monotone)
                }
                if let selected = picked?.date, selected == point.date {
                    RuleMark(x: .value("时间", selected))
                        .foregroundStyle(Color.secondary.opacity(0.4))
                }
            }
            .chartForegroundStyleScale(domain: item.series.map(\.label), range: colors)
            .chartLegend(position: .top, alignment: .leading)
            .chartLegend(item.series.count > 1 ? .visible : .hidden)
            .chartXSelection(value: $selected)
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                    AxisGridLine()
                    AxisValueLabel {
                        if let number = value.as(Double.self) { Text(MetricText.format(number, item.format)).monospacedDigit() }
                    }
                }
            }
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { value in
                    AxisGridLine()
                    AxisValueLabel {
                        if let date = value.as(Date.self) { Text(tick(date)).monospacedDigit() }
                    }
                }
            }
            .frame(height: 180)
        }
        .modifier(TileBackground())
    }

    private var bucketWidth: TimeInterval {
        window.upperBound.timeIntervalSince(window.lowerBound) / Double(period.buckets)
    }

    private func tick(_ date: Date) -> String {
        period == .day
            ? date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute())
            : date.formatted(.dateTime.month(.defaultDigits).day())
    }

    private func caption(_ selection: (date: Date, values: [(String, Double?)])) -> String {
        let time =
            period == .day
            ? selection.date.formatted(date: .omitted, time: .shortened)
            : selection.date.formatted(.dateTime.month().day().hour())
        let values = selection.values.map { label, value in
            (item.series.count > 1 ? "\(label) " : "") + MetricText.format(value, item.format)
        }
        return ([time] + values).joined(separator: "  ")
    }
}

private struct HeadlineTile: View {
    let item: DashboardItem
    let ratio: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(item.title).font(.footnote).foregroundStyle(.secondary)
            Text(MetricText.format(ratio, .percent))
                .font(.system(size: 26, weight: .bold))
                .monospacedDigit()
            if let ratio {
                ProgressView(value: min(max(ratio, 0), 1))
                    .tint(.accentColor)
            }
            if let description = item.description {
                Text(description).font(.caption).foregroundStyle(.secondary)
            }
        }
        .modifier(TileBackground())
        .accessibilityElement(children: .combine)
    }
}

private struct RankingTile: View {
    let item: DashboardItem
    let rows: [(label: String, value: Double)]

    var body: some View {
        let largest = max(rows.map(\.value).max() ?? 0, 1)
        VStack(alignment: .leading, spacing: 10) {
            Text(item.title).font(.subheadline.weight(.semibold))
            ForEach(rows, id: \.label) { row in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(row.label).font(.footnote)
                        Spacer()
                        Text(MetricText.format(row.value, item.format))
                            .font(.footnote)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    GeometryReader { proxy in
                        Capsule()
                            .fill(Color.accentColor.opacity(0.75))
                            .frame(width: max(4, proxy.size.width * row.value / largest))
                    }
                    .frame(height: 6)
                    .accessibilityHidden(true)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .modifier(TileBackground())
    }
}

/// A number's explanation and exact value.
private struct StatDetailSheet: View {
    let item: DashboardItem
    let value: Double?
    let change: Double?
    let period: MetricPeriod
    let live: Bool

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("数值") {
                        Text(exact).monospacedDigit()
                    }
                    LabeledContent("范围", value: live ? String(localized: "实时") : String(localized: "最近 \(period.title)"))
                    if let change {
                        LabeledContent("后半段比前半段") {
                            Text(MetricText.change(change))
                                .monospacedDigit()
                                .foregroundStyle(MetricText.color(change, item.polarity))
                        }
                    }
                } footer: {
                    if let description = item.description { Text(description) }
                }
                Section("指标") {
                    ForEach(item.target.metrics, id: \.self) { metric in
                        Text(metric).font(.footnote.monospaced()).textSelection(.enabled)
                    }
                }
            }
            .navigationTitle(item.title)
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    /// Not shortened: 12,345 rather than 1.2万.
    private var exact: String {
        guard let value else { return "—" }
        switch item.format {
        case .number: return value.formatted(.number.precision(.fractionLength(0...2)))
        default: return MetricText.format(value, item.format)
        }
    }
}
