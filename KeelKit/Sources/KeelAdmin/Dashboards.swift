import Foundation
import JMAP

// Stalwart's dashboards (enterprise): which metrics each tile shows and how
// to add them up come with the schema (`dashboards`); the numbers come from
// the stored history (`x:Metric`) and the live stream (`/api/live/metrics`).
// See docs/ADMIN.md.

/// One page of tiles.
public struct Dashboard: Decodable, Sendable, Hashable, Identifiable {
    public var id: String
    public var label: String
    public var items: [DashboardItem]

    public init(id: String, label: String, items: [DashboardItem]) {
        self.id = id
        self.label = label
        self.items = items
    }

    private enum CodingKeys: String, CodingKey { case id, label, items, cards, charts }

    /// The overview lists its tiles in `items`; the other pages have
    /// `cards` (stats) and then `charts`.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? id
        let items = try c.decodeIfPresent([Lenient<DashboardItem>].self, forKey: .items)?.compactMap(\.value) ?? []
        if !items.isEmpty {
            self.items = items
        } else {
            let cards = try c.decodeIfPresent([Lenient<DashboardItem>].self, forKey: .cards) ?? []
            let charts = try c.decodeIfPresent([Lenient<DashboardItem>].self, forKey: .charts) ?? []
            self.items =
                cards.compactMap(\.value).map { $0.as(.stat) } + charts.compactMap(\.value).map { $0.as(.chart) }
        }
    }
}

/// Decodes what it can; a tile of a kind Keel doesn't know is left out.
private struct Lenient<Value: Decodable>: Decodable {
    var value: Value?
    init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
}

/// One tile: a number, a chart, a ratio or a ranking.
public struct DashboardItem: Decodable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Decodable, Sendable { case stat, chart, headline, ranking }
    public enum Source: String, Decodable, Sendable { case live, history }
    public enum ChartKind: String, Decodable, Sendable { case line, area, bar }
    public enum Polarity: String, Decodable, Sendable { case higherIsBetter, lowerIsBetter, neutral }

    public var kind: Kind
    public var title: String
    public var icon: String?
    public var description: String?
    /// A stat's.
    public var source: Source = .history
    public var target: MetricTarget = MetricTarget(metrics: [])
    public var format: MetricFormat = .number
    public var sparkline = false
    public var delta = false
    /// Unset: a change is neither good nor bad (more mail received).
    public var polarity: Polarity = .neutral
    /// A chart's or a ranking's.
    public var chartKind: ChartKind = .line
    public var series: [MetricSeries] = []
    public var stacked = false
    /// A headline's: numerator over denominator.
    public var numerator: [String] = []
    public var denominator: [String] = []

    public var id: String { "\(kind.rawValue)|\(title)|\(target.metrics.joined(separator: ","))" }

    public init(kind: Kind, title: String, target: MetricTarget = MetricTarget(metrics: [])) {
        self.kind = kind
        self.title = title
        self.target = target
    }

    private enum CodingKeys: String, CodingKey {
        case type, title, icon, description, source, metrics, aggregate, scope, format, valueFormat, sparkline, delta,
            polarity, kind, series, stacked, numerator, denominator
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Cards and charts outside `items` have no type; `as(_:)` sets it.
        kind = try c.decodeIfPresent(Kind.self, forKey: .type) ?? .stat
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        source = (try? c.decodeIfPresent(Source.self, forKey: .source)) ?? .history
        target = MetricTarget(
            metrics: try c.decodeIfPresent([String].self, forKey: .metrics) ?? [],
            aggregate: (try? c.decodeIfPresent(MetricTarget.Aggregate.self, forKey: .aggregate)) ?? .sum,
            scope: (try? c.decodeIfPresent(MetricTarget.Scope.self, forKey: .scope)) ?? .cluster)
        format =
            (try? c.decodeIfPresent(MetricFormat.self, forKey: .format))
            ?? (try? c.decodeIfPresent(MetricFormat.self, forKey: .valueFormat)) ?? .number
        sparkline = try c.decodeIfPresent(Bool.self, forKey: .sparkline) ?? false
        delta = try c.decodeIfPresent(Bool.self, forKey: .delta) ?? false
        polarity = (try? c.decodeIfPresent(Polarity.self, forKey: .polarity)) ?? .neutral
        chartKind = (try? c.decodeIfPresent(ChartKind.self, forKey: .kind)) ?? .line
        series = try c.decodeIfPresent([MetricSeries].self, forKey: .series) ?? []
        stacked = try c.decodeIfPresent(Bool.self, forKey: .stacked) ?? false
        numerator = try c.decodeIfPresent([String].self, forKey: .numerator) ?? []
        denominator = try c.decodeIfPresent([String].self, forKey: .denominator) ?? []
        if kind == .headline {
            let aggregate = (try? c.decodeIfPresent(MetricTarget.Aggregate.self, forKey: .aggregate)) ?? .sum
            let scope = (try? c.decodeIfPresent(MetricTarget.Scope.self, forKey: .scope)) ?? .cluster
            target = MetricTarget(metrics: numerator, aggregate: aggregate, scope: scope)
        }
    }

    func `as`(_ kind: Kind) -> DashboardItem {
        var item = self
        item.kind = kind
        return item
    }

    /// The headline's denominator, added up the same way as its numerator.
    public var denominatorTarget: MetricTarget {
        MetricTarget(metrics: denominator, aggregate: target.aggregate, scope: target.scope)
    }

    /// The metrics read from the history.
    public var historyMetrics: Set<String> {
        switch kind {
        case .stat: return source == .history ? Set(target.metrics) : []
        case .chart, .ranking: return Set(series.flatMap(\.target.metrics))
        case .headline: return Set(numerator + denominator)
        }
    }

    /// The metrics read from the live stream.
    public var liveMetrics: Set<String> {
        kind == .stat && source == .live ? Set(target.metrics) : []
    }
}

/// One line of a chart or one row of a ranking.
public struct MetricSeries: Decodable, Sendable, Hashable {
    public var label: String
    public var target: MetricTarget

    public init(label: String, target: MetricTarget) {
        self.label = label
        self.target = target
    }

    private enum CodingKeys: String, CodingKey { case label, metrics, aggregate, scope }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        target = MetricTarget(
            metrics: try c.decodeIfPresent([String].self, forKey: .metrics) ?? [],
            aggregate: (try? c.decodeIfPresent(MetricTarget.Aggregate.self, forKey: .aggregate)) ?? .sum,
            scope: (try? c.decodeIfPresent(MetricTarget.Scope.self, forKey: .scope)) ?? .cluster)
    }
}

/// Which metrics a number adds up, and how.
public struct MetricTarget: Sendable, Hashable {
    public enum Aggregate: String, Decodable, Sendable { case sum, avg, last }
    /// A gauge's nodes: added together (`node`, such as memory: each node
    /// has its own) or the largest (`cluster`: every node sees the same).
    public enum Scope: String, Decodable, Sendable { case node, cluster }

    public var metrics: [String]
    public var aggregate: Aggregate
    public var scope: Scope

    public init(metrics: [String], aggregate: Aggregate = .sum, scope: Scope = .cluster) {
        self.metrics = metrics
        self.aggregate = aggregate
        self.scope = scope
    }
}

public enum MetricFormat: String, Decodable, Sendable { case number, bytes, duration, percent }

/// One reading: a counter's count over its interval, a gauge's level, or a
/// histogram's count and sum.
public struct MetricSample: Sendable, Hashable {
    public enum Kind: String, Sendable { case counter = "Counter", gauge = "Gauge", histogram = "Histogram" }

    public var kind: Kind
    public var metric: String
    public var count: Double
    public var sum: Double
    public var nodeId: Int
    /// Nil for live readings, which are all "now".
    public var timestamp: Date?

    public init(
        kind: Kind, metric: String, count: Double, sum: Double = 0, nodeId: Int = 0, timestamp: Date? = nil
    ) {
        self.kind = kind
        self.metric = metric
        self.count = count
        self.sum = sum
        self.nodeId = nodeId
        self.timestamp = timestamp
    }

    public init?(_ value: JSONValue) {
        guard let type = value["@type"]?.stringValue, let kind = Kind(rawValue: type),
            let metric = value["metric"]?.stringValue, let count = value["count"]?.number
        else { return nil }
        if kind == .histogram && value["sum"]?.number == nil { return nil }
        self.init(
            kind: kind, metric: metric, count: count, sum: value["sum"]?.number ?? 0,
            nodeId: value["nodeId"]?.intValue ?? 0,
            timestamp: value["timestamp"]?.stringValue.flatMap(JMAPCoding.parseDate))
    }

    /// One `metrics` event of the live stream.
    public static func batch(_ data: String) -> [MetricSample] {
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: Data(data.utf8)) else { return [] }
        return (value.arrayValue ?? [value]).compactMap(MetricSample.init)
    }
}

extension JSONValue {
    var number: Double? {
        switch self {
        case .int(let value): return Double(value)
        case .double(let value): return value
        default: return nil
        }
    }
}

/// The time a dashboard covers.
public enum MetricPeriod: String, CaseIterable, Sendable, Identifiable {
    case day = "24h", week = "7d", month = "30d", quarter = "90d"

    public var id: String { rawValue }

    public var duration: TimeInterval {
        switch self {
        case .day: return 86_400
        case .week: return 7 * 86_400
        case .month: return 30 * 86_400
        case .quarter: return 90 * 86_400
        }
    }

    /// How many points a chart has.
    public var buckets: Int {
        switch self {
        // Readings are hourly: no bucket narrower than an hour.
        case .day: return 24
        case .week: return 56
        case .month: return 60
        case .quarter: return 90
        }
    }

    public var title: String {
        switch self {
        case .day: return String(localized: "24 小时")
        case .week: return String(localized: "7 天")
        case .month: return String(localized: "30 天")
        case .quarter: return String(localized: "90 天")
        }
    }

    /// Up to `now`.
    public func window(endingAt now: Date) -> ClosedRange<Date> {
        now.addingTimeInterval(-duration)...now
    }
}

/// Adding samples up the way the server's dashboards do.
public enum MetricMath {
    public static let sparklineBuckets = 20

    /// One number for `target` out of `samples` (already the target's own
    /// or not; others are skipped). Counters add up (or average); a
    /// histogram gives its mean (sum over count); a gauge gives each
    /// node's last or average level, nodes added up (`node` scope) or the
    /// largest (`cluster`). Nil when there is nothing to go on.
    public static func value(
        _ target: MetricTarget, _ samples: [MetricSample], carried: [(nodeId: Int, value: Double)] = []
    ) -> Double? {
        let wanted = Set(target.metrics)
        var selected = samples.filter { wanted.contains($0.metric) }
        if target.aggregate == .last { selected = latest(selected) }
        var counters: [Double] = []
        var histograms: [String: (count: Double, sum: Double)] = [:]
        var gauges: [Int: [Double]] = [:]
        for sample in selected {
            switch sample.kind {
            case .counter: counters.append(sample.count)
            case .histogram:
                let so = histograms[sample.metric] ?? (0, 0)
                histograms[sample.metric] = (so.count + sample.count, so.sum + sample.sum)
            case .gauge: gauges[sample.nodeId, default: []].append(sample.count)
            }
        }
        for (nodeId, value) in carried { gauges[nodeId, default: []].append(value) }
        var result: Double?
        if !counters.isEmpty { result = combine(counters, target.aggregate) }
        let means = histograms.values.filter { $0.count > 0 }.map { $0.sum / $0.count }
        if !means.isEmpty { result = (result ?? 0) + combine(means, target.aggregate) }
        if !gauges.isEmpty {
            let levels = gauges.values.map { combine($0, target.aggregate) }
            result = (result ?? 0) + (target.scope == .node ? levels.reduce(0, +) : levels.max()!)
        }
        return result
    }

    private static func combine(_ values: [Double], _ aggregate: MetricTarget.Aggregate) -> Double {
        let sum = values.reduce(0, +)
        return aggregate == .avg ? sum / Double(values.count) : sum
    }

    /// The newest sample of each metric on each node.
    static func latest(_ samples: [MetricSample]) -> [MetricSample] {
        var newest: [String: MetricSample] = [:]
        for sample in samples {
            let key = "\(sample.nodeId):\(sample.metric)"
            if let held = newest[key], let a = held.timestamp, let b = sample.timestamp, b < a { continue }
            newest[key] = sample
        }
        return Array(newest.values)
    }

    /// `count` values evenly over `window`, nil where there is nothing.
    /// A node's gauge read less often than a bucket is wide (hourly
    /// readings in half-hour buckets) keeps its last level until the next
    /// reading is due, instead of dropping to nothing in between.
    public static func buckets(
        _ target: MetricTarget, _ samples: [MetricSample], window: ClosedRange<Date>, count: Int
    ) -> [Double?] {
        let wanted = Set(target.metrics)
        let selected = samples.filter { wanted.contains($0.metric) }
        let start = window.lowerBound.timeIntervalSince1970
        let span = window.upperBound.timeIntervalSince1970 - start
        guard count > 0, span > 0 else { return [] }
        var buckets = [[MetricSample]](repeating: [], count: count)
        for sample in selected {
            guard let time = sample.timestamp?.timeIntervalSince1970, time >= start, time <= start + span else {
                continue
            }
            buckets[min(count - 1, Int((time - start) / span * Double(count)))].append(sample)
        }
        let intervals = target.scope == .node ? readingIntervals(selected) : [:]
        guard !intervals.isEmpty else { return buckets.map { value(target, $0) } }
        let width = span / Double(count)
        var last: [String: (nodeId: Int, time: Double, value: Double)] = [:]
        return buckets.enumerated().map { index, bucket in
            let bucketStart = start + width * Double(index)
            var newest: [String: (nodeId: Int, time: Double, value: Double)] = [:]
            for sample in bucket where sample.kind == .gauge {
                let key = "\(sample.nodeId):\(sample.metric)"
                let time = sample.timestamp?.timeIntervalSince1970 ?? 0
                if let held = newest[key], held.time > time { continue }
                newest[key] = (sample.nodeId, time, sample.count)
            }
            var carried: [(nodeId: Int, value: Double)] = []
            for (key, held) in last where newest[key] == nil {
                if let interval = intervals[key], bucketStart - held.time < interval {
                    carried.append((held.nodeId, held.value))
                }
            }
            last.merge(newest) { $1 }
            return value(target, bucket, carried: carried)
        }
    }

    /// For a chart: counters with no reading are zero; a stacked gauge
    /// keeps its last level so the stack has no holes.
    public static func chartBuckets(
        _ target: MetricTarget, _ samples: [MetricSample], window: ClosedRange<Date>, count: Int, stacked: Bool
    ) -> [Double?] {
        let values = buckets(target, samples, window: window, count: count)
        let wanted = Set(target.metrics)
        switch samples.first(where: { wanted.contains($0.metric) })?.kind {
        case .gauge?:
            guard stacked else { return values }
            var held = 0.0
            return values.map { value in
                if let value { held = value }
                return held
            }
        case .histogram? where !stacked:
            return values
        default:
            return values.map { $0 ?? 0 }
        }
    }

    /// The middle of each bucket, for a chart's x axis.
    public static func bucketDates(window: ClosedRange<Date>, count: Int) -> [Date] {
        let span = window.upperBound.timeIntervalSince(window.lowerBound)
        return (0..<count).map { window.lowerBound.addingTimeInterval(span / Double(count) * (Double($0) + 0.5)) }
    }

    /// How often each node reads each gauge: the median gap.
    static func readingIntervals(_ samples: [MetricSample]) -> [String: Double] {
        var times: [String: [Double]] = [:]
        for sample in samples where sample.kind == .gauge {
            guard let time = sample.timestamp?.timeIntervalSince1970 else { continue }
            times["\(sample.nodeId):\(sample.metric)", default: []].append(time)
        }
        var intervals: [String: Double] = [:]
        for (key, list) in times where list.count > 1 {
            let sorted = list.sorted()
            let gaps = zip(sorted.dropFirst(), sorted).map { $0 - $1 }.filter { $0 > 0 }.sorted()
            guard !gaps.isEmpty else { continue }
            let mid = gaps.count / 2
            intervals[key] = gaps.count % 2 == 1 ? gaps[mid] : (gaps[mid - 1] + gaps[mid]) / 2
        }
        return intervals
    }

    /// The second half of the window against the first, in percent; nil
    /// when the first half has nothing to compare with.
    public static func change(_ target: MetricTarget, _ samples: [MetricSample], window: ClosedRange<Date>) -> Double? {
        let middle = window.lowerBound.addingTimeInterval(window.upperBound.timeIntervalSince(window.lowerBound) / 2)
        var first: [MetricSample] = []
        var second: [MetricSample] = []
        for sample in samples {
            guard let time = sample.timestamp else { continue }
            if time < middle { first.append(sample) } else { second.append(sample) }
        }
        let before = value(target, first) ?? 0
        let after = value(target, second) ?? 0
        guard before != 0 else { return nil }
        return ((after - before) / abs(before) * 1000).rounded() / 10
    }

    /// Numerator over denominator; nil without a denominator.
    public static func ratio(_ item: DashboardItem, _ samples: [MetricSample]) -> Double? {
        let denominator = value(item.denominatorTarget, samples) ?? 0
        guard denominator > 0 else { return nil }
        return (value(item.target, samples) ?? 0) / denominator
    }

    /// A ranking's rows, largest first; equal ones in the schema's order.
    public static func ranking(_ item: DashboardItem, _ samples: [MetricSample]) -> [(label: String, value: Double)] {
        item.series.enumerated()
            .map { (index: $0, label: $1.label, value: value($1.target, samples) ?? 0) }
            .sorted { ($0.value, -$0.index) > ($1.value, -$1.index) }
            .map { ($0.label, $0.value) }
    }
}

extension AdminService {
    /// Stored readings of these metrics within the window (on one node, or
    /// all). Needs `sysMetricQuery` and `sysMetricGet`.
    public func metricHistory(_ metrics: Set<String>, window: ClosedRange<Date>, nodeId: Int? = nil) async throws
        -> [MetricSample]
    {
        guard !metrics.isEmpty else { return [] }
        var filter: [String: JSONValue] = [
            "timestampIsGreaterThanOrEqual": .string(JMAPCoding.formatDate(window.lowerBound)),
            "timestampIsLessThanOrEqual": .string(JMAPCoding.formatDate(window.upperBound)),
            "metric": .strings(metrics.sorted()),
        ]
        if let nodeId { filter["nodeId"] = .int(nodeId) }
        // Every page, however many: a total from part of the readings
        // would look right and be wrong.
        var samples: [MetricSample] = []
        var position = 0
        while true {
            try Task.checkCancellation()
            let page = try await page("x:Metric", filter: filter, position: position, limit: 500)
            samples += page.ordered.compactMap(MetricSample.init)
            position += page.ids.count
            if page.ids.isEmpty || page.ids.count < 500 || (page.total.map { position >= $0 } ?? false) {
                return samples
            }
        }
    }

    /// The current readings of these metrics, a batch every `interval`
    /// seconds, until cancelled. Needs `liveMetrics`.
    public func liveMetrics(_ metrics: Set<String>, interval: Int = 30) async throws
        -> AsyncThrowingStream<[MetricSample], Error>
    {
        let list = metrics.sorted().joined(separator: ",")
        let query = list.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? list
        let events = try await client.events(
            path: "/api/live/metrics?interval=\(interval)&metrics=\(query)", idleTimeout: TimeInterval(interval + 60))
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await event in events where event.event == "metrics" {
                        continuation.yield(MetricSample.batch(event.data))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

extension CharacterSet {
    /// What may stand unescaped in a query value.
    static let urlQueryValueAllowed: CharacterSet = {
        var set = CharacterSet.urlQueryAllowed
        set.remove(charactersIn: "&=+?#")
        return set
    }()
}
