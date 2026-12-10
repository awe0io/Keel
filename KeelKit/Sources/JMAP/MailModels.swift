import Foundation

// RFC 8621 data types. Properties a partial `get` may leave out decode with
// defaults, so the same type reads both full objects and slim list rows.

public struct Mailbox: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var parentId: String?
    public var role: String?
    public var sortOrder: Int
    public var totalEmails: Int
    public var unreadEmails: Int
    public var totalThreads: Int
    public var unreadThreads: Int
    public var myRights: Rights?

    public struct Rights: Codable, Sendable, Hashable {
        public var mayReadItems: Bool = true
        public var mayAddItems: Bool = true
        public var mayRemoveItems: Bool = true
        public var maySetSeen: Bool = true
        public var maySetKeywords: Bool = true
        public var mayCreateChild: Bool = true
        public var mayRename: Bool = true
        public var mayDelete: Bool = true
        public var maySubmit: Bool = true
    }

    public init(
        id: String, name: String, parentId: String? = nil, role: String? = nil, sortOrder: Int = 0,
        totalEmails: Int = 0, unreadEmails: Int = 0, totalThreads: Int = 0, unreadThreads: Int = 0,
        myRights: Rights? = nil
    ) {
        self.id = id
        self.name = name
        self.parentId = parentId
        self.role = role
        self.sortOrder = sortOrder
        self.totalEmails = totalEmails
        self.unreadEmails = unreadEmails
        self.totalThreads = totalThreads
        self.unreadThreads = unreadThreads
        self.myRights = myRights
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        parentId = try c.decodeIfPresent(String.self, forKey: .parentId)
        role = try c.decodeIfPresent(String.self, forKey: .role)
        sortOrder = try c.decodeIfPresent(Int.self, forKey: .sortOrder) ?? 0
        totalEmails = try c.decodeIfPresent(Int.self, forKey: .totalEmails) ?? 0
        unreadEmails = try c.decodeIfPresent(Int.self, forKey: .unreadEmails) ?? 0
        totalThreads = try c.decodeIfPresent(Int.self, forKey: .totalThreads) ?? 0
        unreadThreads = try c.decodeIfPresent(Int.self, forKey: .unreadThreads) ?? 0
        myRights = try c.decodeIfPresent(Rights.self, forKey: .myRights)
    }

    public static let properties = [
        "id", "name", "parentId", "role", "sortOrder", "totalEmails", "unreadEmails", "totalThreads",
        "unreadThreads", "myRights",
    ]
    public static let countProperties = ["totalEmails", "unreadEmails", "totalThreads", "unreadThreads"]
}

/// Mailbox roles (RFC 8621 §2, IANA "IMAP Mailbox Name Attributes").
public enum MailboxRole: String, Sendable, CaseIterable {
    case inbox, drafts, sent, archive, junk, trash, important, all, flagged
}

public struct EmailAddress: Codable, Sendable, Hashable {
    public var name: String?
    public var email: String

    public init(name: String? = nil, email: String) {
        self.name = name
        self.email = email
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        // Group syntax and broken headers can leave `email` null.
        email = try c.decodeIfPresent(String.self, forKey: .email) ?? ""
    }

    /// The name if there is one, else the address.
    public var displayName: String {
        if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty { return name }
        return email
    }
}

public struct EmailBodyPart: Codable, Sendable, Hashable {
    public var partId: String?
    public var blobId: String?
    public var size: Int
    public var name: String?
    public var type: String
    public var charset: String?
    public var disposition: String?
    public var cid: String?
    public var subParts: [EmailBodyPart]?

    public init(
        partId: String? = nil, blobId: String? = nil, size: Int = 0, name: String? = nil, type: String,
        charset: String? = nil, disposition: String? = nil, cid: String? = nil
    ) {
        self.partId = partId
        self.blobId = blobId
        self.size = size
        self.name = name
        self.type = type
        self.charset = charset
        self.disposition = disposition
        self.cid = cid
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        partId = try c.decodeIfPresent(String.self, forKey: .partId)
        blobId = try c.decodeIfPresent(String.self, forKey: .blobId)
        size = try c.decodeIfPresent(Int.self, forKey: .size) ?? 0
        name = try c.decodeIfPresent(String.self, forKey: .name)
        type = try c.decodeIfPresent(String.self, forKey: .type) ?? "application/octet-stream"
        charset = try c.decodeIfPresent(String.self, forKey: .charset)
        disposition = try c.decodeIfPresent(String.self, forKey: .disposition)
        cid = try c.decodeIfPresent(String.self, forKey: .cid)
        subParts = try c.decodeIfPresent([EmailBodyPart].self, forKey: .subParts)
    }

    public var isInline: Bool { disposition?.lowercased() == "inline" }
    public var isImage: Bool { type.lowercased().hasPrefix("image/") }

    public static let properties = ["partId", "blobId", "size", "name", "type", "charset", "disposition", "cid"]
}

public struct EmailBodyValue: Codable, Sendable, Hashable {
    public var value: String
    public var isEncodingProblem: Bool
    public var isTruncated: Bool

    public init(value: String, isEncodingProblem: Bool = false, isTruncated: Bool = false) {
        self.value = value
        self.isEncodingProblem = isEncodingProblem
        self.isTruncated = isTruncated
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        value = try c.decode(String.self, forKey: .value)
        isEncodingProblem = try c.decodeIfPresent(Bool.self, forKey: .isEncodingProblem) ?? false
        isTruncated = try c.decodeIfPresent(Bool.self, forKey: .isTruncated) ?? false
    }
}

public struct Email: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var blobId: String?
    public var threadId: String
    public var mailboxIds: [String: Bool]
    public var keywords: [String: Bool]
    public var size: Int
    public var receivedAt: Date
    public var messageId: [String]?
    public var inReplyTo: [String]?
    public var references: [String]?
    public var sender: [EmailAddress]?
    public var from: [EmailAddress]?
    public var to: [EmailAddress]?
    public var cc: [EmailAddress]?
    public var bcc: [EmailAddress]?
    public var replyTo: [EmailAddress]?
    public var subject: String?
    public var sentAt: Date?
    public var hasAttachment: Bool
    public var preview: String?
    public var bodyValues: [String: EmailBodyValue]?
    public var textBody: [EmailBodyPart]?
    public var htmlBody: [EmailBodyPart]?
    public var attachments: [EmailBodyPart]?

    public init(
        id: String, threadId: String, mailboxIds: [String: Bool], keywords: [String: Bool] = [:], size: Int = 0,
        receivedAt: Date, from: [EmailAddress]? = nil, to: [EmailAddress]? = nil, cc: [EmailAddress]? = nil,
        subject: String? = nil, preview: String? = nil, hasAttachment: Bool = false
    ) {
        self.id = id
        self.threadId = threadId
        self.mailboxIds = mailboxIds
        self.keywords = keywords
        self.size = size
        self.receivedAt = receivedAt
        self.from = from
        self.to = to
        self.cc = cc
        self.subject = subject
        self.preview = preview
        self.hasAttachment = hasAttachment
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        blobId = try c.decodeIfPresent(String.self, forKey: .blobId)
        threadId = try c.decodeIfPresent(String.self, forKey: .threadId) ?? id
        mailboxIds = try c.decodeIfPresent([String: Bool].self, forKey: .mailboxIds) ?? [:]
        keywords = try c.decodeIfPresent([String: Bool].self, forKey: .keywords) ?? [:]
        size = try c.decodeIfPresent(Int.self, forKey: .size) ?? 0
        receivedAt = try c.decodeIfPresent(Date.self, forKey: .receivedAt) ?? Date(timeIntervalSince1970: 0)
        messageId = try c.decodeIfPresent([String].self, forKey: .messageId)
        inReplyTo = try c.decodeIfPresent([String].self, forKey: .inReplyTo)
        references = try c.decodeIfPresent([String].self, forKey: .references)
        sender = try c.decodeIfPresent([EmailAddress].self, forKey: .sender)
        from = try c.decodeIfPresent([EmailAddress].self, forKey: .from)
        to = try c.decodeIfPresent([EmailAddress].self, forKey: .to)
        cc = try c.decodeIfPresent([EmailAddress].self, forKey: .cc)
        bcc = try c.decodeIfPresent([EmailAddress].self, forKey: .bcc)
        replyTo = try c.decodeIfPresent([EmailAddress].self, forKey: .replyTo)
        subject = try c.decodeIfPresent(String.self, forKey: .subject)
        sentAt = try c.decodeIfPresent(Date.self, forKey: .sentAt)
        hasAttachment = try c.decodeIfPresent(Bool.self, forKey: .hasAttachment) ?? false
        preview = try c.decodeIfPresent(String.self, forKey: .preview)
        bodyValues = try c.decodeIfPresent([String: EmailBodyValue].self, forKey: .bodyValues)
        textBody = try c.decodeIfPresent([EmailBodyPart].self, forKey: .textBody)
        htmlBody = try c.decodeIfPresent([EmailBodyPart].self, forKey: .htmlBody)
        attachments = try c.decodeIfPresent([EmailBodyPart].self, forKey: .attachments)
    }

    /// What a list row needs.
    public static let listProperties = [
        "id", "blobId", "threadId", "mailboxIds", "keywords", "size", "receivedAt", "from", "to", "cc",
        "subject", "preview", "hasAttachment", "sentAt",
    ]

    /// What the reader needs, including bodies.
    public static let fullProperties = [
        "id", "blobId", "threadId", "mailboxIds", "keywords", "size", "receivedAt", "messageId", "inReplyTo",
        "references", "sender", "from", "to", "cc", "bcc", "replyTo", "subject", "sentAt", "hasAttachment",
        "preview", "bodyValues", "textBody", "htmlBody", "attachments",
    ]

    public func has(_ keyword: String) -> Bool { keywords[keyword] == true }
    public var isSeen: Bool { has(Keyword.seen) }
    public var isFlagged: Bool { has(Keyword.flagged) }
    public var isDraft: Bool { has(Keyword.draft) }
    /// Some body text was cut short by the server.
    public var hasTruncatedBody: Bool { bodyValues?.values.contains { $0.isTruncated } ?? false }
    public var isAnswered: Bool { has(Keyword.answered) }

    public func isIn(_ mailboxId: String) -> Bool { mailboxIds[mailboxId] == true }
}

public enum Keyword {
    public static let seen = "$seen"
    public static let flagged = "$flagged"
    public static let draft = "$draft"
    public static let answered = "$answered"
    public static let forwarded = "$forwarded"
    /// Spam training: Stalwart learns spam from `$junk` and ham from `$notjunk`.
    public static let junk = "$junk"
    public static let notJunk = "$notjunk"

    /// Keywords the server sets for its own bookkeeping, never shown.
    public static let hidden: Set<String> = ["$hasattachment", "$hasnoattachment"]
}

public struct EmailThread: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var emailIds: [String]

    public init(id: String, emailIds: [String]) {
        self.id = id
        self.emailIds = emailIds
    }
}

public struct Identity: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var email: String
    public var replyTo: [EmailAddress]?
    public var bcc: [EmailAddress]?
    public var textSignature: String?
    public var htmlSignature: String?
    public var mayDelete: Bool

    public init(id: String, name: String, email: String) {
        self.id = id
        self.name = name
        self.email = email
        self.mayDelete = true
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        email = try c.decodeIfPresent(String.self, forKey: .email) ?? ""
        replyTo = try c.decodeIfPresent([EmailAddress].self, forKey: .replyTo)
        bcc = try c.decodeIfPresent([EmailAddress].self, forKey: .bcc)
        textSignature = try c.decodeIfPresent(String.self, forKey: .textSignature)
        htmlSignature = try c.decodeIfPresent(String.self, forKey: .htmlSignature)
        mayDelete = try c.decodeIfPresent(Bool.self, forKey: .mayDelete) ?? false
    }

    public var address: EmailAddress { EmailAddress(name: name.isEmpty ? nil : name, email: email) }
}

public struct SearchSnippet: Codable, Sendable, Hashable {
    public var emailId: String
    public var subject: String?
    public var preview: String?
}

/// RFC 9425.
public struct Quota: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var resourceType: String
    public var used: Int
    public var hardLimit: Int
    public var scope: String?
    public var name: String?
    public var types: [String]?
    public var warnLimit: Int?
    public var softLimit: Int?
}

public struct VacationResponse: Codable, Sendable, Hashable {
    public var id: String
    public var isEnabled: Bool
    public var fromDate: Date?
    public var toDate: Date?
    public var subject: String?
    public var textBody: String?
    public var htmlBody: String?
}
