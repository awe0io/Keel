import Foundation

/// Capability URNs Keel uses.
public enum Capability {
    public static let core = "urn:ietf:params:jmap:core"
    public static let mail = "urn:ietf:params:jmap:mail"
    public static let submission = "urn:ietf:params:jmap:submission"
    public static let vacationResponse = "urn:ietf:params:jmap:vacationresponse"
    public static let quota = "urn:ietf:params:jmap:quota"
    public static let sieve = "urn:ietf:params:jmap:sieve"
    public static let blob = "urn:ietf:params:jmap:blob"
    public static let websocket = "urn:ietf:params:jmap:websocket"
    public static let contacts = "urn:ietf:params:jmap:contacts"
    public static let calendars = "urn:ietf:params:jmap:calendars"
    /// Stalwart's own management API (`x:<Object>/<method>`).
    public static let stalwart = "urn:stalwart:jmap"
}

/// The JMAP session resource (RFC 8620 §2).
public struct Session: Codable, Sendable, Equatable {
    public var capabilities: [String: JSONValue]
    public var accounts: [String: Account]
    public var primaryAccounts: [String: String]
    public var username: String
    public var apiUrl: String
    public var downloadUrl: String
    public var uploadUrl: String
    public var eventSourceUrl: String
    public var state: String

    public struct Account: Codable, Sendable, Equatable {
        public var name: String
        public var isPersonal: Bool
        public var isReadOnly: Bool
        public var accountCapabilities: [String: JSONValue]
    }

    public init(
        capabilities: [String: JSONValue], accounts: [String: Account], primaryAccounts: [String: String],
        username: String, apiUrl: String, downloadUrl: String, uploadUrl: String, eventSourceUrl: String,
        state: String
    ) {
        self.capabilities = capabilities
        self.accounts = accounts
        self.primaryAccounts = primaryAccounts
        self.username = username
        self.apiUrl = apiUrl
        self.downloadUrl = downloadUrl
        self.uploadUrl = uploadUrl
        self.eventSourceUrl = eventSourceUrl
        self.state = state
    }

    public var core: CoreCapabilities {
        (try? capabilities[Capability.core]?.decode(CoreCapabilities.self)) ?? CoreCapabilities()
    }

    /// The account mail lives in.
    public var mailAccountId: String? { primaryAccounts[Capability.mail] }

    public func supports(_ capability: String) -> Bool { capabilities[capability] != nil }

    /// Some capabilities are only listed per account. Stalwart's management
    /// API (`urn:stalwart:jmap`) is one of them.
    public func account(_ accountId: String, supports capability: String) -> Bool {
        accounts[accountId]?.accountCapabilities[capability] != nil
    }

    /// Without credentials Stalwart still answers with a session that has no
    /// accounts. Such a session proves the server is there, not that the user
    /// is signed in.
    public var isAuthenticated: Bool { !accounts.isEmpty && !username.isEmpty }

    /// "Stalwart v1.0.0" from the Sieve capability, when the server is Stalwart.
    public var serverImplementation: String? {
        capabilities[Capability.sieve]?["implementation"]?.stringValue
    }

    public var isStalwart: Bool {
        serverImplementation?.localizedCaseInsensitiveContains("stalwart") == true
            || capabilities[Capability.stalwart] != nil
            || accounts.values.contains { $0.accountCapabilities[Capability.stalwart] != nil }
    }
}

public struct CoreCapabilities: Codable, Sendable, Equatable {
    public var maxSizeUpload: Int = 50_000_000
    public var maxConcurrentUpload: Int = 4
    public var maxSizeRequest: Int = 10_000_000
    public var maxConcurrentRequests: Int = 4
    public var maxCallsInRequest: Int = 16
    public var maxObjectsInGet: Int = 500
    public var maxObjectsInSet: Int = 500

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = CoreCapabilities()
        maxSizeUpload = try c.decodeIfPresent(Int.self, forKey: .maxSizeUpload) ?? fallback.maxSizeUpload
        maxConcurrentUpload =
            try c.decodeIfPresent(Int.self, forKey: .maxConcurrentUpload) ?? fallback.maxConcurrentUpload
        maxSizeRequest = try c.decodeIfPresent(Int.self, forKey: .maxSizeRequest) ?? fallback.maxSizeRequest
        maxConcurrentRequests =
            try c.decodeIfPresent(Int.self, forKey: .maxConcurrentRequests) ?? fallback.maxConcurrentRequests
        maxCallsInRequest = try c.decodeIfPresent(Int.self, forKey: .maxCallsInRequest) ?? fallback.maxCallsInRequest
        maxObjectsInGet = try c.decodeIfPresent(Int.self, forKey: .maxObjectsInGet) ?? fallback.maxObjectsInGet
        maxObjectsInSet = try c.decodeIfPresent(Int.self, forKey: .maxObjectsInSet) ?? fallback.maxObjectsInSet
    }
}

/// Session URLs resolved to absolute ones. Stalwart sends every URL relative
/// (`/jmap/`), so they are resolved against the URL the session came from.
public struct SessionEndpoints: Sendable, Equatable {
    public let sessionURL: URL
    public let session: Session

    public init(session: Session, sessionURL: URL) {
        self.session = session
        self.sessionURL = sessionURL
    }

    public var apiURL: URL? { resolve(session.apiUrl) }

    public func uploadURL(accountId: String) -> URL? {
        resolve(Self.expand(session.uploadUrl, ["accountId": accountId]))
    }

    public func downloadURL(accountId: String, blobId: String, name: String, type: String) -> URL? {
        // "", "." or ".." would be read as a path step and take the blob id
        // with it (`…/blob/../file` is `…/file`).
        let name = name.allSatisfy { $0 == "." } ? "attachment" : name
        return resolve(
            Self.expand(
                session.downloadUrl,
                ["accountId": accountId, "blobId": blobId, "name": name, "type": type]
            ))
    }

    public func eventSourceURL(types: String = "*", closeAfter: String = "no", ping: Int = 60) -> URL? {
        resolve(
            Self.expand(
                session.eventSourceUrl,
                ["types": types, "closeafter": closeAfter, "ping": String(ping)]
            ))
    }

    func resolve(_ string: String) -> URL? {
        URL(string: string, relativeTo: sessionURL)?.absoluteURL
    }

    /// Expands the simple `{name}` variables RFC 8620 uses. Values are
    /// percent-encoded so a file name with spaces or slashes stays one segment.
    static func expand(_ template: String, _ values: [String: String]) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?&=+#")
        var result = template
        for (key, value) in values {
            let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            result = result.replacingOccurrences(of: "{\(key)}", with: encoded)
        }
        return result
    }
}
