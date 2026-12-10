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
