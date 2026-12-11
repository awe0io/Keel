import Foundation

/// The automatic reply while away (RFC 8621 §8). One per account, with the
/// id `singleton`.
public struct VacationResponse: Codable, Sendable, Hashable {
    public var id: String
    public var isEnabled: Bool
    /// Replies only from / until these times, when set.
    public var fromDate: Date?
    public var toDate: Date?
    public var subject: String?
    public var textBody: String?
    public var htmlBody: String?

    public init(
        id: String = "singleton", isEnabled: Bool = false, fromDate: Date? = nil, toDate: Date? = nil,
        subject: String? = nil, textBody: String? = nil, htmlBody: String? = nil
    ) {
        self.id = id
        self.isEnabled = isEnabled
        self.fromDate = fromDate
        self.toDate = toDate
        self.subject = subject
        self.textBody = textBody
        self.htmlBody = htmlBody
    }

    /// Every settable property, cleared ones as `null` (an `/set` update
    /// leaves out what it does not change).
    public var patch: [String: JSONValue] {
        func date(_ value: Date?) -> JSONValue { value.map { .string(JMAPCoding.formatDate($0)) } ?? .null }
        func text(_ value: String?) -> JSONValue { value.map(JSONValue.string) ?? .null }
        return [
            "isEnabled": .bool(isEnabled), "fromDate": date(fromDate), "toDate": date(toDate),
            "subject": text(subject), "textBody": text(textBody), "htmlBody": text(htmlBody),
        ]
    }
}

/// A filter rule run on delivery (Stalwart's `x:MailRule`). Conditions and
/// actions stay as JSON, so rules made in the web admin keep everything
/// Keel does not edit.
public struct MailRule: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var isEnabled: Bool
    /// Rules run in this order.
    public var position: Int
    /// `{"matchAll": {"0": {"@type": "From", …}}, "matchAny": {}, "matchNone": {}}`
    public var conditions: JSONValue
    /// `{"moveTo": {"<mailboxId>": true}, "addKeywords": {"$seen": true}, …}`
    public var actions: JSONValue

    public init(id: String, name: String, isEnabled: Bool, position: Int, conditions: JSONValue, actions: JSONValue) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.position = position
        self.conditions = conditions
        self.actions = actions
    }

    public static let properties = ["id", "name", "isEnabled", "position", "conditions", "actions"]
}

/// A password for one app or device (Stalwart's `x:AppPassword`). The
/// secret is shown once, when it is made.
public struct AppPassword: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var description: String
    public var createdAt: Date?
    public var expiresAt: Date?

    public init(id: String, description: String, createdAt: Date? = nil, expiresAt: Date? = nil) {
        self.id = id
        self.description = description
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }

    public static let properties = ["id", "description", "createdAt", "expiresAt"]
}

/// An address that delivers to this account without showing its real
/// address (Stalwart's `x:MaskedEmail`). One with `expiresAt` is a
/// temporary address: the server stops accepting mail for it then.
public struct MaskedEmail: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var email: String
    /// What it is for, e.g. the site it was given to.
    public var description: String?
    public var forDomain: String?
    public var enable: Bool
    public var createdAt: Date?
    public var expiresAt: Date?

    public init(
        id: String, email: String, description: String? = nil, forDomain: String? = nil, enable: Bool = true,
        createdAt: Date? = nil, expiresAt: Date? = nil
    ) {
        self.id = id
        self.email = email
        self.description = description
        self.forDomain = forDomain
        self.enable = enable
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        email = try container.decodeIfPresent(String.self, forKey: .email) ?? ""
        description = try container.decodeIfPresent(String.self, forKey: .description)
        forDomain = try container.decodeIfPresent(String.self, forKey: .forDomain)
        // Left out when it is the default.
        enable = try container.decodeIfPresent(Bool.self, forKey: .enable) ?? true
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt)
        expiresAt = try container.decodeIfPresent(Date.self, forKey: .expiresAt)
    }

    public var isTemporary: Bool { expiresAt != nil }

    public func isExpired(at now: Date = Date()) -> Bool {
        expiresAt.map { $0 <= now } ?? false
    }

    public static let properties = ["id", "email", "description", "forDomain", "enable", "createdAt", "expiresAt"]
}

extension MaskedEmail {
    /// Temporary ones that still work first, soonest to expire on top; then
    /// the lasting ones, newest first; expired ones last.
    public static func sorted(_ addresses: [MaskedEmail], now: Date = Date()) -> [MaskedEmail] {
        func rank(_ address: MaskedEmail) -> Int {
            if address.isExpired(at: now) { return 2 }
            return address.isTemporary ? 0 : 1
        }
        return addresses.sorted { a, b in
            let (ra, rb) = (rank(a), rank(b))
            if ra != rb { return ra < rb }
            if ra == 0 { return a.expiresAt! < b.expiresAt! }
            return (a.createdAt ?? .distantPast) > (b.createdAt ?? .distantPast)
        }
    }
}
