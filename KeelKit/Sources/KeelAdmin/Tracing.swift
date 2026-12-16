import Foundation
import JMAP

// Stalwart's live tracing (enterprise): every event the server logs, as it
// happens (`/api/live/tracing`), optionally narrowed by keywords and by
// key = value filters. See docs/ADMIN.md.

/// One event: its name (`smtp.connection-start`, an `EventType`), when, and
/// what it carries.
public struct TraceEvent: Sendable, Hashable, Identifiable {
    public var id: Int
    public var event: String
    public var timestamp: Date?
    public var values: [TraceKeyValue]

    public init(id: Int, event: String, timestamp: Date?, values: [TraceKeyValue]) {
        self.id = id
        self.event = event
        self.timestamp = timestamp
        self.values = values
    }

    /// The value under a key (`remoteIp`, `spanId`…), if it has one.
    public subscript(key: String) -> TraceValue? {
        values.first { $0.key == key }?.value
    }

    /// The connection or task it belongs to: events of one SMTP session
    /// share it.
    public var spanId: String? {
        self["spanId"].map(\.text)
    }

    /// From the stream or a stored trace: `{event, timestamp, keyValues}`,
    /// `keyValues` a list or an object keyed "0", "1"…
    public init?(_ value: JSONValue, id: Int) {
        guard let event = value["event"]?.stringValue else { return nil }
        self.init(
            id: id, event: event, timestamp: value["timestamp"]?.stringValue.flatMap(JMAPCoding.parseDate),
            values: TraceKeyValue.list(value["keyValues"]))
    }

    /// One `trace` event of the stream; ids go on from `nextId`.
    public static func batch(_ data: String, nextId: Int) -> [TraceEvent] {
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: Data(data.utf8)) else { return [] }
        return TraceValue.elements(value).enumerated().compactMap { TraceEvent($1, id: nextId + $0) }
    }

    /// The keys worth a glance in a list, in this order.
    public static let summaryKeys = [
        "remoteIp", "accountName", "accountId", "from", "to", "domain", "hostname", "queueId", "reason", "details",
        "code", "result", "size", "elapsed",
    ]

    /// A line for the list: the first few of `summaryKeys` it has.
    public var summary: String {
        Self.summaryKeys.compactMap { key in self[key].map(\.text).flatMap { $0.isEmpty ? nil : $0 } }
            .prefix(3).joined(separator: " · ")
    }
}

public struct TraceKeyValue: Sendable, Hashable {
    public var key: String
    public var value: TraceValue

    public init(key: String, value: TraceValue) {
        self.key = key
        self.value = value
    }

    static func list(_ value: JSONValue?) -> [TraceKeyValue] {
        guard let value else { return [] }
        return TraceValue.elements(value).compactMap { item in
            guard let key = item["key"]?.stringValue else { return nil }
            return TraceKeyValue(key: key, value: TraceValue(item["value"]))
        }
    }
}

public indirect enum TraceValue: Sendable, Hashable {
    case string(String)
    case integer(Int)
    case boolean(Bool)
    case float(Double)
    case date(Date)
    /// Milliseconds.
    case duration(Double)
    case ip(String)
    case list([TraceValue])
    case event(String, [TraceKeyValue])
    case null

    public init(_ value: JSONValue?) {
        guard let value, let type = value["@type"]?.stringValue else {
            self = .null
            return
        }
        let raw = value["value"]
        switch type {
        case "String": self = raw?.stringValue.map(TraceValue.string) ?? .fallback(raw)
        case "IpAddr": self = raw?.stringValue.map(TraceValue.ip) ?? .fallback(raw)
        case "UTCDateTime":
            self = raw?.stringValue.flatMap(JMAPCoding.parseDate).map(TraceValue.date) ?? .fallback(raw)
        case "UnsignedInt", "Integer":
            if let number = raw?.intValue {
                self = .integer(number)
            } else if let text = raw?.stringValue {
                self = .string(text)
            } else {
                self = .fallback(raw)
            }
        case "Boolean": self = raw?.boolValue.map(TraceValue.boolean) ?? .fallback(raw)
        case "Float": self = raw?.number.map(TraceValue.float) ?? .fallback(raw)
        case "Duration": self = raw?.number.map(TraceValue.duration) ?? .fallback(raw)
        case "List": self = .list(raw.map(Self.elements)?.map { TraceValue($0) } ?? [])
        case "Event":
            self = .event(value["event"]?.stringValue ?? "", TraceKeyValue.list(raw))
        case "Null": self = .null
        default: self = .fallback(raw)
        }
    }

    /// A value of an unexpected shape, as JSON text.
    private static func fallback(_ raw: JSONValue?) -> TraceValue {
        guard let raw, let data = try? JSONEncoder().encode(raw), let text = String(data: data, encoding: .utf8)
        else { return .null }
        return .string(text)
    }

    /// A list, or an object keyed "0", "1"… in that order.
    static func elements(_ value: JSONValue) -> [JSONValue] {
        if let array = value.arrayValue { return array }
        guard let object = value.objectValue else { return [] }
        if object["event"] != nil { return [value] }
        return object.sorted { (Int($0.key) ?? .max, $0.key) < (Int($1.key) ?? .max, $1.key) }.map(\.value)
    }

    /// Plain text, for lists, copying and sharing.
    public var text: String {
        switch self {
        case .string(let text), .ip(let text): return text
        case .integer(let number): return String(number)
        case .boolean(let flag): return flag ? String(localized: "是") : String(localized: "否")
        case .float(let number): return number.formatted(.number.precision(.fractionLength(0...3)))
        case .date(let date): return JMAPCoding.formatDate(date)
        case .duration(let ms): return Self.duration(ms)
        case .list(let items): return items.map(\.text).joined(separator: ", ")
        case .event(let name, let values):
            let inner = values.map { "\($0.key)=\($0.value.text)" }.joined(separator: ", ")
            return inner.isEmpty ? name : String(localized: "\(name)（\(inner)）")
        case .null: return ""
        }
    }

    /// "850 毫秒", "2.5 秒", "3 分 20 秒".
    public static func duration(_ ms: Double) -> String {
        if ms < 1000 { return String(localized: "\(Int(ms.rounded())) 毫秒") }
        let seconds = ms / 1000
        if seconds < 60 { return String(localized: "\(seconds.formatted(.number.precision(.fractionLength(0...1)))) 秒") }
        let whole = Int(seconds.rounded())
        if whole < 3600 { return String(localized: "\(whole / 60) 分 \(whole % 60) 秒") }
        return String(localized: "\(whole / 3600) 小时 \(whole % 3600 / 60) 分")
    }
}

extension AdminService {
    /// The server's events as they happen, a batch at a time, until
    /// cancelled. `keywords` narrows them to events mentioning any of the
    /// words; each filter to events whose `key` is `value`. Needs
    /// `liveTracing`.
    public func liveTracing(keywords: String = "", filters: [(key: String, value: String)] = []) async throws
        -> AsyncThrowingStream<[TraceEvent], Error>
    {
        var query: [String] = []
        func encode(_ text: String) -> String {
            text.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? text
        }
        let words = keywords.trimmingCharacters(in: .whitespaces)
        if !words.isEmpty { query.append("filter=\(encode(words))") }
        for filter in filters where filter.key != "filter" && filter.key != "token" {
            query.append("\(encode(filter.key))=\(encode(filter.value))")
        }
        let path = "/api/live/tracing" + (query.isEmpty ? "" : "?" + query.joined(separator: "&"))
        // The server pings now and then on a quiet stream.
        let events = try await client.events(path: path, idleTimeout: 300)
        return AsyncThrowingStream { continuation in
            let task = Task {
                var nextId = 0
                do {
                    for try await event in events where event.event == "trace" {
                        let batch = TraceEvent.batch(event.data, nextId: nextId)
                        nextId += batch.count
                        if !batch.isEmpty { continuation.yield(batch) }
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
