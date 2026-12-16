import Foundation
import JMAP

public enum AdminError: Error, LocalizedError, Equatable {
    case rejected(SetError)
    case notFound
    case badSchema(String)
    /// More items than one action on a whole list takes.
    case tooMany(limit: Int)

    public var errorDescription: String? {
        switch self {
        case .rejected(let error):
            var text = error.description ?? Self.describe(error.type)
            if let properties = error.properties, !properties.isEmpty, properties != [""] {
                text += String(localized: "（\(properties.joined(separator: String(localized: "、")))）")
            }
            return text
        case .notFound:
            return String(localized: "服务器上已经没有这一项了")
        case .badSchema(let detail):
            return String(localized: "服务器的界面描述读不懂：\(detail)")
        case .tooMany(let limit):
            return String(localized: "一次最多处理 \(limit) 项，先用筛选缩小范围再执行")
        }
    }

    /// The server looked at the request and turned it down, so nothing of
    /// it was applied. Otherwise (the connection dropped, the server
    /// failed) it may have been applied without the answer arriving.
    public static func isRefusal(_ error: Error) -> Bool {
        switch error {
        case is AdminError: return true
        case let error as JMAPError:
            switch error {
            case .unauthorized: return true
            // The server's own failures (RFC 8620 §3.6.2) may come after
            // some of the request was applied.
            case .method(let error):
                return !["serverFail", "serverPartialFail", "serverUnavailable"].contains(error.type)
            // 408: the request may still have been under way.
            case .http(let status, _): return (400..<500).contains(status) && status != 408
            default: return false
            }
        default: return false
        }
    }

    private static func describe(_ type: String) -> String {
        switch type {
        case "forbidden": return String(localized: "没有权限")
        case "notFound": return String(localized: "服务器上已经没有这一项了")
        case "invalidProperties", "invalidPatch": return String(localized: "有的值不对")
        case "alreadyExists": return String(localized: "已经有一样的了")
        case "singleton": return String(localized: "这一项不能新建或删除")
        default: return String(localized: "服务器拒绝了：\(type)")
        }
    }
}

/// One page of a list.
public struct AdminPage: Sendable {
    public var ids: [String]
    public var items: [String: JSONValue]
    /// All matches, when the server counted them.
    public var total: Int?
    public var position: Int

    /// The items in query order.
    public var ordered: [JSONValue] { ids.compactMap { items[$0] } }
}

/// Reads and writes any management object with `x:<Object>/get|set|query`.
public struct AdminService: Sendable {
    public let client: JMAPClient
    public let accountId: String

    public init(client: JMAPClient, accountId: String) {
        self.client = client
        self.accountId = accountId
    }

    private func builder() -> RequestBuilder { RequestBuilder(using: [Capability.stalwart]) }

    /// One page of items matching `filter`, with the given properties (all
    /// of them when nil).
    public func page(
        _ objectName: String, filter: [String: JSONValue] = [:], sort: [JSONValue] = [], position: Int = 0,
        limit: Int = 50, properties: [String]? = nil
    ) async throws -> AdminPage {
        var request = builder()
        var arguments: [String: JSONValue] = [
            "accountId": .string(accountId), "position": .int(position), "limit": .int(limit),
            "calculateTotal": true,
        ]
        if !filter.isEmpty { arguments["filter"] = .object(filter) }
        if !sort.isEmpty { arguments["sort"] = .array(sort) }
        let query = request.call("\(objectName)/query", arguments, as: QueryResponse.self)
        var get: [String: JSONValue] = ["accountId": .string(accountId), "#ids": query.reference("/ids")]
        if let properties { get["properties"] = .strings(Array(Set(properties + ["id"])).sorted()) }
        let fetch = request.call("\(objectName)/get", get, as: AdminGetResponse.self)
        let response = try await client.send(request)
        let ids = try response.get(query).ids
        let list = try response.get(fetch).list
        var items: [String: JSONValue] = [:]
        for item in list {
            if let id = item["id"]?.stringValue { items[id] = item }
        }
        let total = try response.get(query).total
        return AdminPage(ids: ids, items: items, total: total, position: position)
    }

    static let maxIds = 100_000

    /// Every id matching `filter`, a page at a time (for actions on a
    /// whole list). More than `maxIds` throws `tooMany`.
    public func allIds(_ objectName: String, filter: [String: JSONValue] = [:], pageSize: Int = 500) async throws
        -> [String]
    {
        var ids: [String] = []
        var seen = Set<String>()
        var position = 0
        while true {
            var request = builder()
            var arguments: [String: JSONValue] = [
                "accountId": .string(accountId), "position": .int(position), "limit": .int(pageSize),
            ]
            if !filter.isEmpty { arguments["filter"] = .object(filter) }
            let query = request.call("\(objectName)/query", arguments, as: QueryResponse.self)
            let page = try await client.send(request).get(query).ids
            position += page.count
            // A list that changes while it is paged may hand one id out
            // twice; it goes in once (#73).
            for id in page where seen.insert(id).inserted { ids.append(id) }
            // Not cut short in silence: an action on the first 100,000 that
            // says it did them all would be wrong (#73). Exactly the limit
            // is fine; one more is not.
            if ids.count > Self.maxIds { throw AdminError.tooMany(limit: Self.maxIds) }
            if page.count < pageSize { return ids }
            // A list moving under the pages without end.
            if position > 2 * Self.maxIds { throw AdminError.tooMany(limit: Self.maxIds) }
        }
    }

    /// Items by id, with the given properties (all when nil).
    /// Many ids go in batches of what the server takes in one get.
    public func get(_ objectName: String, ids: [String]?, properties: [String]? = nil) async throws -> [JSONValue] {
        guard let ids else { return try await getBatch(objectName, ids: nil, properties: properties) }
        let size = max(1, await limits().maxObjectsInGet)
        var list: [JSONValue] = []
        for start in stride(from: 0, to: ids.count, by: size) {
            let chunk = Array(ids[start..<min(start + size, ids.count)])
            list += try await getBatch(objectName, ids: chunk, properties: properties)
        }
        return list
    }

    private func getBatch(_ objectName: String, ids: [String]?, properties: [String]?) async throws -> [JSONValue] {
        var request = builder()
        var arguments: [String: JSONValue] = [
            "accountId": .string(accountId), "ids": ids.map { .strings($0) } ?? .null,
        ]
        if let properties { arguments["properties"] = .strings(Array(Set(properties + ["id"])).sorted()) }
        let call = request.call("\(objectName)/get", arguments, as: AdminGetResponse.self)
        return try await client.send(request).get(call).list
    }

    /// The server's limits on one request, the defaults if unknown.
    private func limits() async -> CoreCapabilities {
        (try? await client.currentEndpoints().session.core) ?? CoreCapabilities()
    }

    /// One item with every property; `singleton` for singletons.
    public func get(_ objectName: String, id: String) async throws -> JSONValue {
        guard let item = try await get(objectName, ids: [id]).first else { throw AdminError.notFound }
        return item
    }

    /// Makes an item. Returns what the server sent back: at least `id`, and
    /// for some objects more (a generated secret, an action's result).
    @discardableResult
    public func create(_ objectName: String, _ value: [String: JSONValue]) async throws -> [String: JSONValue] {
        let response = try await set(objectName, ["create": ["new": .object(value)]])
        if let error = response.notCreated?["new"] { throw AdminError.rejected(error) }
        guard let created = response.created?["new"]?.objectValue else {
            throw AdminError.rejected(SetError(type: "notCreated"))
        }
        return created
    }

    /// Changes some properties of an item. Returns what the server sent
    /// back about it (usually nothing).
    @discardableResult
    public func update(_ objectName: String, id: String, _ patch: [String: JSONValue]) async throws -> JSONValue? {
        let response = try await set(objectName, ["update": [id: .object(patch)]])
        if let error = response.notUpdated?[id] { throw AdminError.rejected(error) }
        return response.updated?[id] ?? nil
    }

    /// Sets the same properties on many items, in batches the server takes.
    public func update(_ objectName: String, ids: [String], _ patch: [String: JSONValue], batch: Int = 100) async throws {
        let batch = max(1, min(batch, await limits().maxObjectsInSet))
        // Each id once: a dictionary with the same key twice would trap.
        var seen = Set<String>()
        let ids = ids.filter { seen.insert($0).inserted }
        for start in stride(from: 0, to: ids.count, by: batch) {
            let chunk = ids[start..<min(start + batch, ids.count)]
            let update = JSONValue.object(Dictionary(uniqueKeysWithValues: chunk.map { ($0, JSONValue.object(patch)) }))
            let response = try await set(objectName, ["update": update])
            if let error = response.notUpdated?.values.first { throw AdminError.rejected(error) }
        }
    }

    public func destroy(_ objectName: String, ids: [String], batch: Int = 100) async throws {
        let batch = max(1, min(batch, await limits().maxObjectsInSet))
        // Each id once: a dictionary with the same key twice would trap.
        var seen = Set<String>()
        let ids = ids.filter { seen.insert($0).inserted }
        for start in stride(from: 0, to: ids.count, by: batch) {
            let chunk = Array(ids[start..<min(start + batch, ids.count)])
            let response = try await set(objectName, ["destroy": .strings(chunk)])
            if let error = response.notDestroyed?.values.first { throw AdminError.rejected(error) }
        }
    }

    private func set(_ objectName: String, _ arguments: [String: JSONValue]) async throws -> AdminSetResponse {
        var request = builder()
        var arguments = arguments
        arguments["accountId"] = .string(accountId)
        let call = request.call("\(objectName)/set", arguments, as: AdminSetResponse.self)
        return try await client.send(request).get(call)
    }

    // MARK: Outside JMAP

    /// What the account may do: `/api/account`.
    public func accountInfo() async throws -> AdminAccountInfo {
        let (data, _) = try await client.fetch(path: "/api/account")
        return try JSONDecoder().decode(AdminAccountInfo.self, from: data)
    }
}

/// `*/get` with items left as JSON.
public struct AdminGetResponse: Decodable, Sendable {
    public var list: [JSONValue]
    public var notFound: [String]?
}

/// `*/set` keeping what the server sends back about each item as JSON.
public struct AdminSetResponse: Decodable, Sendable {
    public var created: [String: JSONValue]?
    public var updated: [String: JSONValue?]?
    public var destroyed: [String]?
    public var notCreated: [String: SetError]?
    public var notUpdated: [String: SetError]?
    public var notDestroyed: [String: SetError]?
}
