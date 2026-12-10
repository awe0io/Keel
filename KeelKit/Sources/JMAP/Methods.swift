import Foundation

/// `Foo/get` (RFC 8620 §5.1).
public struct GetResponse<T: Decodable & Sendable>: Decodable, Sendable {
    public var accountId: String
    public var state: String?
    public var list: [T]
    public var notFound: [String]

    enum CodingKeys: String, CodingKey { case accountId, state, list, notFound }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accountId = try c.decode(String.self, forKey: .accountId)
        state = try c.decodeIfPresent(String.self, forKey: .state)
        list = try c.decode([T].self, forKey: .list)
        // Stalwart sends `null` instead of `[]` for SearchSnippet/get.
        notFound = try c.decodeIfPresent([String].self, forKey: .notFound) ?? []
    }
}

/// `Foo/changes` (RFC 8620 §5.2).
public struct ChangesResponse: Decodable, Sendable, Equatable {
    public var accountId: String
    public var oldState: String
    public var newState: String
    public var hasMoreChanges: Bool
    public var created: [String]
    public var updated: [String]
    public var destroyed: [String]
    /// Mailbox/changes only: set when nothing but the counts changed.
    public var updatedProperties: [String]?
}

/// `Foo/query` (RFC 8620 §5.5).
public struct QueryResponse: Decodable, Sendable, Equatable {
    public var accountId: String
    public var queryState: String
    public var canCalculateChanges: Bool
    public var position: Int
    public var ids: [String]
    public var total: Int?
    public var limit: Int?
}

/// `Foo/set` (RFC 8620 §5.3).
public struct SetResponse: Decodable, Sendable, Equatable {
    public var accountId: String
    public var oldState: String?
    public var newState: String?
    /// Server-set properties of each created object, keyed by creation id.
    public var created: [String: JSONValue]?
    public var updated: [String: JSONValue]?
    public var destroyed: [String]?
    public var notCreated: [String: SetError]?
    public var notUpdated: [String: SetError]?
    public var notDestroyed: [String: SetError]?

    /// The server id of the object created as `creationId`.
    public func createdId(_ creationId: String) -> String? {
        created?[creationId]?["id"]?.stringValue
    }

    /// The first failure in this response, if any.
    public var firstError: SetError? {
        notCreated?.values.first ?? notUpdated?.values.first ?? notDestroyed?.values.first
    }
}

public struct SetError: Error, Decodable, Sendable, Equatable {
    public var type: String
    public var description: String?
    public var properties: [String]?

    public init(type: String, description: String? = nil, properties: [String]? = nil) {
        self.type = type
        self.description = description
        self.properties = properties
    }
}

/// Response to an upload (RFC 8620 §6.1).
public struct UploadResponse: Decodable, Sendable, Equatable {
    public var accountId: String
    public var blobId: String
    public var type: String
    public var size: Int
}

/// What the server pushes when data changes (RFC 8620 §7.1).
public struct StateChange: Decodable, Sendable, Equatable {
    /// accountId → type name → new state.
    public var changed: [String: [String: String]]

    public init(changed: [String: [String: String]]) {
        self.changed = changed
    }
}

/// Builders for the standard method arguments, so call sites stay short.
public enum Args {
    public static func get(
        accountId: String, ids: JSONValue? = nil, properties: [String]? = nil
    ) -> [String: JSONValue] {
        var args: [String: JSONValue] = ["accountId": .string(accountId), "ids": ids ?? .null]
        if let properties { args["properties"] = .strings(properties) }
        return args
    }

    /// `ids` as a back-reference to an earlier call's result.
    public static func get(
        accountId: String, idsFrom reference: JSONValue, properties: [String]? = nil
    ) -> [String: JSONValue] {
        var args: [String: JSONValue] = ["accountId": .string(accountId), "#ids": reference]
        if let properties { args["properties"] = .strings(properties) }
        return args
    }

    public static func changes(accountId: String, since state: String, maxChanges: Int = 256) -> [String: JSONValue] {
        ["accountId": .string(accountId), "sinceState": .string(state), "maxChanges": .int(maxChanges)]
    }
}
