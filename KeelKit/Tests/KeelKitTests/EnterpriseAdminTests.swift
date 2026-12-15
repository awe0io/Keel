import Foundation
import Testing

@testable import JMAP
@testable import KeelAdmin

@Suite("Dashboards")
struct DashboardTests {
    /// v1.2.4's eleven dashboards, as `/api/schema` has them.
    static func dashboards() throws -> [Dashboard] {
        try JSONDecoder().decode([Dashboard].self, from: Fixture.data("dashboards.json"))
    }

    @Test func readsEveryDashboard() throws {
        let dashboards = try Self.dashboards()
        #expect(dashboards.count == 11)
        let overview = try #require(dashboards.first)
        #expect(overview.id == "overview")
        #expect(Set(overview.items.map(\.kind)) == [.stat, .chart, .headline, .ranking])
        let received = try #require(overview.items.first)
        #expect(received.title == "Received Messages")
        #expect(received.source == .history)
        #expect(received.target.metrics == ["queue.message-queued"])
        #expect(received.sparkline && received.delta)
        #expect(received.polarity == .neutral)
        let memory = try #require(overview.items.first { $0.title == "Server Memory" })
        #expect(memory.target.scope == .node)
        #expect(memory.target.aggregate == .last)
        #expect(memory.format == .bytes)
        let clean = try #require(overview.items.first { $0.kind == .headline })
        #expect(clean.target.metrics == ["message-ingest.ham"])
        #expect(clean.denominatorTarget.metrics == ["message-ingest.ham", "message-ingest.spam"])
        // The other pages: cards, then charts.
        let network = try #require(dashboards.first { $0.id == "network" })
        #expect(network.items.first?.kind == .stat)
        #expect(network.items.first?.source == .live)
        #expect(network.items.last?.kind == .chart)
        #expect(network.items.contains { !$0.liveMetrics.isEmpty })
        #expect(dashboards.allSatisfy { !$0.items.isEmpty })
    }

    @Test func comesWithTheSchemaAndInChinese() throws {
        let json = "{\"dashboards\": \(try Fixture.text("dashboards.json"))}"
        let schema = try AdminSchema.decode(Data(json.utf8)).inChinese()
        #expect(schema.dashboards.count == 11)
        #expect(schema.dashboards.first?.items.first?.title != "Received Messages")
        // A broken dashboard leaves the rest of the schema alone.
        let broken = try AdminSchema.decode(Data(#"{"dashboards": 5, "layouts": []}"#.utf8))
        #expect(broken.dashboards.isEmpty)
    }

    private func at(_ minutes: Double) -> Date {
        Date(timeIntervalSince1970: 1_800_000_000 + minutes * 60)
    }

    @Test func addsUpEachKindOfMetric() {
        let samples = [
            MetricSample(kind: .counter, metric: "in", count: 3, timestamp: at(0)),
            MetricSample(kind: .counter, metric: "in", count: 5, timestamp: at(60)),
            MetricSample(kind: .histogram, metric: "time", count: 2, sum: 30, timestamp: at(0)),
            MetricSample(kind: .histogram, metric: "time", count: 8, sum: 20, timestamp: at(60)),
            MetricSample(kind: .gauge, metric: "mem", count: 100, nodeId: 1, timestamp: at(0)),
            MetricSample(kind: .gauge, metric: "mem", count: 300, nodeId: 1, timestamp: at(60)),
            MetricSample(kind: .gauge, metric: "mem", count: 50, nodeId: 2, timestamp: at(30)),
        ]
        #expect(MetricMath.value(MetricTarget(metrics: ["in"]), samples) == 8)
        #expect(MetricMath.value(MetricTarget(metrics: ["in"], aggregate: .avg), samples) == 4)
        // Weighted: 50 over 10 readings, not the mean of 15 and 2.5.
        #expect(MetricMath.value(MetricTarget(metrics: ["time"]), samples) == 5)
        // Each node's last level; nodes added, or the largest.
        #expect(MetricMath.value(MetricTarget(metrics: ["mem"], aggregate: .last, scope: .node), samples) == 350)
        #expect(MetricMath.value(MetricTarget(metrics: ["mem"], aggregate: .last), samples) == 300)
        #expect(MetricMath.value(MetricTarget(metrics: ["none"]), samples) == nil)
    }

    @Test func spreadsReadingsOverBuckets() {
        let window = at(0)...at(240)
        let counters = [0.0, 30, 90, 200].map { MetricSample(kind: .counter, metric: "in", count: 1, timestamp: at($0)) }
        let target = MetricTarget(metrics: ["in"])
        #expect(MetricMath.buckets(target, counters, window: window, count: 4) == [2, 1, nil, 1])
        #expect(MetricMath.chartBuckets(target, counters, window: window, count: 4, stacked: false) == [2, 1, 0, 1])
        // An hourly gauge in half-hour buckets keeps its level in between.
        let gauges = [0.0, 60, 120].map {
            MetricSample(kind: .gauge, metric: "mem", count: $0 + 10, nodeId: 1, timestamp: at($0))
        }
        let memory = MetricTarget(metrics: ["mem"], aggregate: .last, scope: .node)
        #expect(MetricMath.buckets(memory, gauges, window: at(0)...at(180), count: 6) == [10, 10, 70, 70, 130, 130])
        #expect(MetricMath.bucketDates(window: window, count: 4).first == at(30))
    }

    @Test func comparesHalvesRatiosAndRanks() {
        let window = at(0)...at(120)
        let samples = [
            MetricSample(kind: .counter, metric: "ham", count: 4, timestamp: at(10)),
            MetricSample(kind: .counter, metric: "ham", count: 6, timestamp: at(100)),
            MetricSample(kind: .counter, metric: "spam", count: 10, timestamp: at(100)),
        ]
        #expect(MetricMath.change(MetricTarget(metrics: ["ham"]), samples, window: window) == 50)
        #expect(MetricMath.change(MetricTarget(metrics: ["spam"]), samples, window: window) == nil)
        var clean = DashboardItem(kind: .headline, title: "Clean", target: MetricTarget(metrics: ["ham"]))
        clean.denominator = ["ham", "spam"]
        #expect(MetricMath.ratio(clean, samples) == 0.5)
        clean.denominator = ["none"]
        #expect(MetricMath.ratio(clean, samples) == nil)
        var ranking = DashboardItem(kind: .ranking, title: "Rejections")
        ranking.series = [
            MetricSeries(label: "Ham", target: MetricTarget(metrics: ["ham"])),
            MetricSeries(label: "Spam", target: MetricTarget(metrics: ["spam"])),
        ]
        // A tie keeps the schema's order.
        #expect(MetricMath.ranking(ranking, samples).map(\.label) == ["Ham", "Spam"])
        let more = samples + [MetricSample(kind: .counter, metric: "spam", count: 1, timestamp: at(110))]
        #expect(MetricMath.ranking(ranking, more).map(\.label) == ["Spam", "Ham"])
    }

    @Test func readsLiveBatches() {
        let batch = MetricSample.batch(
            #"[{"metric":"queue.count","@type":"Gauge","count":3},{"metric":"x","@type":"Histogram","count":1}]"#)
        #expect(batch == [MetricSample(kind: .gauge, metric: "queue.count", count: 3)])
    }

    @Test func asksForHistoryAndTheLiveStream() async throws {
        let stream = Data("event: metrics\ndata: [{\"metric\":\"user.count\",\"@type\":\"Gauge\",\"count\":7}]\n\n".utf8)
        let transport = MockTransport { _ in (200, stream) }
        let client = JMAPClient(
            sessionURL: URL(string: "https://mail.example.org/jmap/session")!,
            authenticator: BasicAuthenticator(username: "admin", password: "x"), transport: transport)
        let service = AdminService(client: client, accountId: "a")
        var batches: [[MetricSample]] = []
        for try await batch in try await service.liveMetrics(["user.count", "queue.count"]) { batches.append(batch) }
        #expect(batches == [[MetricSample(kind: .gauge, metric: "user.count", count: 7)]])
        #expect(transport.requests.last?.url?.absoluteString == "https://mail.example.org/api/live/metrics?interval=30&metrics=queue.count,user.count")
    }
}

@Suite("Live tracing")
struct TracingTests {
    @Test func readsTheStream() throws {
        let events = EventSourceParser.parse(try Fixture.text("live_tracing.txt"))
        var next = 0
        var traces: [TraceEvent] = []
        for event in events where event.event == "trace" {
            let batch = TraceEvent.batch(event.data, nextId: next)
            next += batch.count
            traces += batch
        }
        #expect(traces.map(\.event) == ["smtp.connection-start", "smtp.connection-end", "delivery.attempt-start"])
        #expect(traces.map(\.id) == [0, 1, 2])
        let start = traces[0]
        #expect(start.values.map(\.key) == ["listenerId", "localPort", "remoteIp", "spanId"])
        #expect(start["remoteIp"] == .ip("192.0.2.7"))
        #expect(start["localPort"] == .integer(25))
        #expect(start.spanId == "18446744073709551615")
        #expect(start.spanId == traces[1].spanId)
        #expect(start.summary == "192.0.2.7")
        #expect(traces[1]["elapsed"]?.text == "1.2 秒" || traces[1]["elapsed"]?.text == "1.3 秒")
        let attempt = traces[2]
        #expect(attempt["to"]?.text == "a@example.org, b@example.org")
        #expect(attempt["causedBy"] == .event("smtp.rcpt-to", [TraceKeyValue(key: "code", value: .integer(550))]))
        #expect(attempt["strict"]?.text == "是")
        #expect(attempt["weird"] == .string("\"oops\""))
        #expect(attempt.summary == "a@example.org, b@example.org")
    }

    @Test func formatsDurations() {
        #expect(TraceValue.duration(850) == "850 毫秒")
        #expect(TraceValue.duration(200_000) == "3 分 20 秒")
        #expect(TraceValue.duration(7_500_000) == "2 小时 5 分")
    }

    @Test func asksWithKeywordsAndFilters() async throws {
        let transport = MockTransport { _ in (200, Data("event: ping\ndata: {}\n\n".utf8)) }
        let client = JMAPClient(
            sessionURL: URL(string: "https://mail.example.org/jmap/session")!,
            authenticator: BasicAuthenticator(username: "admin", password: "x"), transport: transport)
        let service = AdminService(client: client, accountId: "a")
        let stream = try await service.liveTracing(
            keywords: " gmail & co ", filters: [("remoteIp", "192.0.2.7"), ("token", "x")])
        for try await _ in stream {}
        #expect(transport.requests.last?.url?.absoluteString == "https://mail.example.org/api/live/tracing?filter=gmail%20%26%20co&remoteIp=192.0.2.7")
    }
}

@Suite("Tenant protection")
struct TenantProtectionTests {
    @Test func keepsTheOwnTenant() {
        var me = AdminSelf(
            accountId: "c",
            account: ["domainId": "b", "memberTenantId": "t", "roles": ["roleIds": ["r": true]]])
        #expect(me.tenantId == "t")
        #expect(me.protection("x:Tenant", id: "t") != nil)
        #expect(me.protection("x:Tenant", id: "u") == nil)
        #expect(me.lockedFields("x:Tenant", id: "t") == ["roles", "permissions"])
        me.include(tenant: ["roles": ["roleIds": ["s": true]]])
        #expect(me.roleIds == ["r", "s"])
        #expect(AdminSelf.properties.contains("memberTenantId"))
    }
}
