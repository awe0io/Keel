import Foundation
import JMAP

/// Quick filters on a mailbox listing.
public enum MailFilter: String, CaseIterable, Sendable, Equatable {
    case all
    case unread
    case flagged
    case attachments

    public var title: String {
        switch self {
        case .all: String(localized: "全部")
        case .unread: String(localized: "未读")
        case .flagged: String(localized: "旗标")
        case .attachments: String(localized: "附件")
        }
    }

    public var symbol: String? {
        switch self {
        case .all: nil
        case .unread: "envelope.badge"
        case .flagged: "flag"
        case .attachments: "paperclip"
        }
    }

    public func matches(_ email: Email) -> Bool {
        switch self {
        case .all: true
        case .unread: !email.isSeen
        case .flagged: email.isFlagged
        case .attachments: email.hasAttachment
        }
    }

    func jmapFilter(in mailboxId: String) -> JSONValue {
        var object: [String: JSONValue] = ["inMailbox": .string(mailboxId)]
        switch self {
        case .all:
            break
        case .unread:
            object["notKeyword"] = .string(Keyword.seen)
        case .flagged:
            object["hasKeyword"] = .string(Keyword.flagged)
        case .attachments:
            object["hasAttachment"] = .bool(true)
        }
        return .object(object)
    }
}

/// One page of a mailbox (or search) listing.
public struct EmailPage: Sendable, Equatable, Codable {
    public var emails: [Email]
    /// threadId → number of emails in the thread.
    public var threadCounts: [String: Int]
    public var position: Int
    public var total: Int?
    public var queryState: String?

    public init(
        emails: [Email], threadCounts: [String: Int], position: Int, total: Int?, queryState: String?
    ) {
        self.emails = emails
        self.threadCounts = threadCounts
        self.position = position
        self.total = total
        self.queryState = queryState
    }

    public var hasMore: Bool {
        guard let total else { return false }
        return position + emails.count < total
    }
}

/// A message to send or keep as a draft.
public struct OutgoingMessage: Sendable, Equatable, Codable {
    public var identityId: String?
    public var from: EmailAddress
    public var to: [EmailAddress]
    public var cc: [EmailAddress]
    public var bcc: [EmailAddress]
    public var subject: String
    public var body: String
    public var inReplyTo: [String]?
    public var references: [String]?
    /// Marked `$answered` once sent.
    public var replyingTo: String?
    /// Marked `$forwarded` once sent.
    public var forwarding: String?
    /// Files already on the server (a forward's, a draft's), sent by blob id.
    public var attachments: [EmailBodyPart]
    /// The Message-ID, without angle brackets. Set once before the first
    /// try and kept for every retry, so a send whose answer got lost can be
    /// found in Sent instead of going out twice.
    public var messageId: String?
    /// A draft written as HTML elsewhere (webmail): its HTML, and the text
    /// the composer showed for it. While that text is not edited, the HTML
    /// goes out with it, so the formatting stays; once edited, plain text.
    public var originalHTML: String?
    public var originalText: String?
    /// Blob ids of the images that HTML shows from its own body: carried
    /// for it, not files of the message, and gone when it is.
    public var htmlImages: Set<String> = []

    /// One of `htmlImages`.
    public func isHTMLImage(_ part: EmailBodyPart) -> Bool {
        part.blobId.map(htmlImages.contains) ?? false
    }

    /// Whether saving or sending this drops the formatting it came with.
    public var losesFormatting: Bool { originalHTML != nil && body != originalText }

    public init(
        identityId: String? = nil, from: EmailAddress, to: [EmailAddress] = [], cc: [EmailAddress] = [],
        bcc: [EmailAddress] = [], subject: String = "", body: String = "", inReplyTo: [String]? = nil,
        references: [String]? = nil, replyingTo: String? = nil, forwarding: String? = nil,
        attachments: [EmailBodyPart] = []
    ) {
        self.identityId = identityId
        self.from = from
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.body = body
        self.inReplyTo = inReplyTo
        self.references = references
        self.replyingTo = replyingTo
        self.forwarding = forwarding
        self.attachments = attachments
    }

    /// Lenient, so drafts kept on the device still load after fields change.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        identityId = try c.decodeIfPresent(String.self, forKey: .identityId)
        from = try c.decodeIfPresent(EmailAddress.self, forKey: .from) ?? EmailAddress(email: "")
        to = try c.decodeIfPresent([EmailAddress].self, forKey: .to) ?? []
        cc = try c.decodeIfPresent([EmailAddress].self, forKey: .cc) ?? []
        bcc = try c.decodeIfPresent([EmailAddress].self, forKey: .bcc) ?? []
        subject = try c.decodeIfPresent(String.self, forKey: .subject) ?? ""
        body = try c.decodeIfPresent(String.self, forKey: .body) ?? ""
        inReplyTo = try c.decodeIfPresent([String].self, forKey: .inReplyTo)
        references = try c.decodeIfPresent([String].self, forKey: .references)
        replyingTo = try c.decodeIfPresent(String.self, forKey: .replyingTo)
        forwarding = try c.decodeIfPresent(String.self, forKey: .forwarding)
        attachments = try c.decodeIfPresent([EmailBodyPart].self, forKey: .attachments) ?? []
        messageId = try c.decodeIfPresent(String.self, forKey: .messageId)
        originalHTML = try c.decodeIfPresent(String.self, forKey: .originalHTML)
        originalText = try c.decodeIfPresent(String.self, forKey: .originalText)
        htmlImages = try c.decodeIfPresent(Set<String>.self, forKey: .htmlImages) ?? []
    }

    /// A new Message-ID on the sender's domain.
    public static func newMessageId(from address: EmailAddress) -> String {
        let domain = address.email.split(separator: "@").last.map(String.init) ?? ""
        return "\(UUID().uuidString.lowercased())@\(domain.isEmpty ? "keel.invalid" : domain)"
    }

    public var recipients: [EmailAddress] { to + cc + bcc }

    public var isEmpty: Bool {
        recipients.isEmpty && subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty
    }
}

public enum MailError: Error, Sendable, Equatable, LocalizedError {
    case noMailAccount
    case missingMailbox(String)
    case noIdentity
    case rejected(SetError)
    /// The message was saved but not sent. `draftId` is the version now in
    /// Drafts, for the composer to replace on the next try. `unconfirmed`:
    /// the server's answer to the submission didn't come back readable, so
    /// it may have been sent after all.
    case notSubmitted(reason: String, draftId: String?, unconfirmed: Bool = false)
    /// A file bigger than the server takes in one upload, in bytes.
    case tooLarge(limit: Int)

    public var errorDescription: String? {
        switch self {
        case .noMailAccount: return String(localized: "这个账号没有邮箱")
        case .missingMailbox(let role): return String(localized: "服务器上没有“\(MailboxTree.roleName(role) ?? role)”邮箱")
        case .noIdentity: return String(localized: "没有可以用来发信的地址，请在 Stalwart 里给账号加一个邮箱地址")
        case .rejected(let error): return error.description ?? String(localized: "服务器拒绝了这个操作（\(error.type)）")
        case .notSubmitted(let reason, _, _): return reason
        case .tooLarge(let limit):
            return String(localized: "文件太大，服务器一次最多收 \(ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file))")
        }
    }
}

/// Mail operations for one account, on top of `JMAPClient`.
public actor MailService {
    public nonisolated let client: JMAPClient
    public nonisolated let accountId: String
    private var mailboxes: [String: Mailbox] = [:]

    public init(client: JMAPClient, accountId: String) {
        self.client = client
        self.accountId = accountId
    }

    /// Connects with the account's stored credential.
    public static func connect(_ account: AccountConfig, store: AccountStore) async throws -> MailService {
        let client = JMAPClient(sessionURL: account.sessionURL, authenticator: try store.authenticator(for: account))
        let session = try await client.fetchSession()
        guard let accountId = session.mailAccountId else { throw MailError.noMailAccount }
        return MailService(client: client, accountId: accountId)
    }

    // MARK: Mailboxes

    /// All mailboxes. Cheap enough (a few dozen) to refetch on every change.
    public func fetchMailboxes() async throws -> [Mailbox] {
        var builder = RequestBuilder()
        let get = builder.call(
            "Mailbox/get", Args.get(accountId: accountId, properties: Mailbox.properties),
            as: GetResponse<Mailbox>.self)
        let list = try await client.send(builder).get(get).list
        mailboxes = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return list
    }

    public func mailbox(role: MailboxRole) -> Mailbox? {
        mailboxes.values.first { $0.role == role.rawValue }
    }

    private func requireMailbox(_ role: MailboxRole) async throws -> Mailbox {
        if let mailbox = mailbox(role: role) { return mailbox }
        _ = try await fetchMailboxes()
        if let mailbox = mailbox(role: role) { return mailbox }
        throw MailError.missingMailbox(role.rawValue)
    }

    /// The archive mailbox, created on first use: Stalwart has none by default.
    /// Archives in a row on a new account share the one creation, and a
    /// failed look-up is not taken for "there is none".
    public func archiveMailbox() async throws -> Mailbox {
        if let archive = mailbox(role: .archive) { return archive }
        if let creating = creatingArchive { return try await creating.value }
        let task = Task { try await self.findOrCreateArchive() }
        creatingArchive = task
        defer { creatingArchive = nil }
        return try await task.value
    }

    private var creatingArchive: Task<Mailbox, Error>?

    private func findOrCreateArchive() async throws -> Mailbox {
        do {
            return try await requireMailbox(.archive)
        } catch MailError.missingMailbox {
            // Really none: made below.
        }
        var builder = RequestBuilder()
        let set = builder.call(
            "Mailbox/set",
            [
                "accountId": .string(accountId),
                "create": ["archive": ["name": "Archive", "role": "archive", "parentId": nil]],
            ],
            as: SetResponse.self)
        let response = try await client.send(builder).get(set)
        if let error = response.notCreated?["archive"] { throw MailError.rejected(error) }
        return try await requireMailbox(.archive)
    }

    /// The folder the temporary addresses' mail goes to, so it stays out
    /// of the inbox: a top-level one of that name, made on first use.
    public func temporaryMailbox() async throws -> Mailbox {
        func find() -> Mailbox? {
            mailboxes.values.first { $0.role == nil && $0.parentId == nil && $0.name == TempMail.folderName }
        }
        if let found = find() { return found }
        _ = try await fetchMailboxes()
        if let found = find() { return found }
        var builder = RequestBuilder()
        let set = builder.call(
            "Mailbox/set",
            [
                "accountId": .string(accountId),
                "create": ["temporary": ["name": .string(TempMail.folderName), "parentId": nil]],
            ],
            as: SetResponse.self)
        let response = try await client.send(builder).get(set)
        if let error = response.notCreated?["temporary"] { throw MailError.rejected(error) }
        _ = try await fetchMailboxes()
        if let found = find() { return found }
        throw MailError.missingMailbox(TempMail.folderName)
    }

    // MARK: Listing

    /// A page of a mailbox, newest first, one row per thread.
    public func emails(
        in mailboxId: String, filter: MailFilter = .all, position: Int = 0, limit: Int = 50
    ) async throws -> EmailPage {
        try await query(filter: filter.jmapFilter(in: mailboxId), position: position, limit: limit)
    }

    /// Full-text search, in one mailbox or everywhere.
    public func search(
        _ text: String, in mailboxId: String?, position: Int = 0, limit: Int = 50
    ) async throws -> EmailPage {
        var filter: [String: JSONValue] = ["text": .string(text)]
        if let mailboxId { filter["inMailbox"] = .string(mailboxId) }
        return try await query(filter: .object(filter), position: position, limit: limit)
    }

    /// Every email received since `date`, newest first, each on its own
    /// (not one per thread), from all mailboxes unless one is given: a
    /// temporary address's mail may land in junk. Filtered on the date (and
    /// mailbox) alone, which the server knows at once; its full-text index
    /// of recipients lags behind delivery.
    public func emails(
        receivedSince date: Date, in mailboxId: String? = nil, unreadOnly: Bool = false, position: Int = 0,
        limit: Int = 50
    ) async throws -> [Email] {
        var filter: [String: JSONValue] = ["after": .string(JMAPCoding.formatDate(date))]
        if let mailboxId { filter["inMailbox"] = .string(mailboxId) }
        if unreadOnly { filter["notKeyword"] = "$seen" }
        var builder = RequestBuilder()
        let query = builder.call(
            "Email/query",
            [
                "accountId": .string(accountId),
                "filter": .object(filter),
                "sort": [["property": "receivedAt", "isAscending": false]],
                "position": .int(position),
                "limit": .int(limit),
            ],
            as: QueryResponse.self)
        let order = try await client.send(builder).get(query).ids
        // Fetched apart, in pieces the server's get limit allows.
        // Bcc too: `TempMail.isAddressed` looks there when a copy keeps it.
        let emails = try await getEmails(order, properties: Email.listProperties + ["bcc"])
        let byId = Dictionary(emails.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return order.compactMap { byId[$0] }
    }

    private func query(filter: JSONValue, position: Int, limit: Int) async throws -> EmailPage {
        // The ids go to one Email/get and one Thread/get: no more than the
        // server takes in a get (#73). A shorter page loads more as it scrolls.
        let limit = min(limit, max(1, await limits().maxObjectsInGet))
        var builder = RequestBuilder()
        let query = builder.call(
            "Email/query",
            [
                "accountId": .string(accountId),
                "filter": filter,
                "sort": [["property": "receivedAt", "isAscending": false]],
                "collapseThreads": true,
                "position": .int(position),
                "limit": .int(limit),
                "calculateTotal": true,
            ],
            as: QueryResponse.self)
        let get = builder.call(
            "Email/get",
            Args.get(accountId: accountId, idsFrom: query.reference("/ids"), properties: Email.listProperties),
            as: GetResponse<Email>.self)
        let threads = builder.call(
            "Thread/get",
            ["accountId": .string(accountId), "#ids": get.reference("/list/*/threadId")],
            as: GetResponse<EmailThread>.self)
        let response = try await client.send(builder)
        let result = try response.get(query)
        let byId = Dictionary(try response.get(get).list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let counts = Dictionary(
            try response.get(threads).list.map { ($0.id, $0.emailIds.count) }, uniquingKeysWith: { a, _ in a })
        return EmailPage(
            emails: result.ids.compactMap { byId[$0] },
            threadCounts: counts,
            position: result.position,
            total: result.total,
            queryState: result.queryState
        )
    }

    /// Every email in a thread with bodies, oldest first.
    public func thread(_ threadId: String) async throws -> [Email] {
        var builder = RequestBuilder()
        let thread = builder.call(
            "Thread/get", ["accountId": .string(accountId), "ids": [.string(threadId)]],
            as: GetResponse<EmailThread>.self)
        var args = Args.get(
            accountId: accountId, idsFrom: thread.reference("/list/*/emailIds"), properties: Email.fullProperties)
        args.merge(Self.bodyArguments) { _, new in new }
        let get = builder.call("Email/get", args, as: GetResponse<Email>.self)
        let response = try await client.send(builder)
        let emails: [Email]
        do {
            emails = try response.get(get).list
        } catch JMAPError.method(let error) where error.type == "requestTooLarge" {
            // Longer than one Email/get may return (500 on Stalwart): fetch in batches.
            let ids = try response.get(thread).list.first?.emailIds ?? []
            emails = try await getEmails(ids, properties: Email.fullProperties, extra: Self.bodyArguments)
        }
        return emails.sorted { $0.receivedAt < $1.receivedAt }
    }

    /// The emails of a thread, limited to one mailbox when given. List rows
    /// stand for whole threads, so moving a row moves all of these.
    public func emailIds(inThread threadId: String, mailbox mailboxId: String?) async throws -> [String] {
        try await emails(inThread: threadId, mailbox: mailboxId, properties: ["id", "mailboxIds"]).map(\.id)
    }

    /// The thread's emails in a mailbox (all of them without one), with
    /// their mailboxes and keywords: what a move changes, to undo it.
    public func emailsToMove(inThread threadId: String, mailbox mailboxId: String?) async throws -> [Email] {
        try await emails(inThread: threadId, mailbox: mailboxId, properties: ["id", "mailboxIds", "keywords"])
    }

    /// Where moving the row `emailId` out of the list `listed` really starts.
    /// The list's mailbox while the thread has mail there. When it has none
    /// (the row came from out-of-date data: a reader left open, a search
    /// result, the temporary mail), the mailbox the row's email is in now,
    /// not Sent or Drafts (`avoiding`) when it is anywhere else too. Nil
    /// when the email is gone or already in `destination`: nothing to move.
    public static func moveSource(
        listed: String, row emailId: String, thread: [Email], destination: String?, avoiding: Set<String> = []
    ) -> String? {
        if listed != destination, thread.contains(where: { $0.isIn(listed) }) { return listed }
        guard let row = thread.first(where: { $0.id == emailId }) else { return nil }
        if let destination, row.isIn(destination) { return nil }
        let places = row.mailboxIds.filter(\.value).map(\.key).sorted()
        return places.first { !avoiding.contains($0) } ?? places.first
    }

    private func emails(inThread threadId: String, mailbox mailboxId: String?, properties: [String]) async throws
        -> [Email]
    {
        var builder = RequestBuilder()
        let thread = builder.call(
            "Thread/get", ["accountId": .string(accountId), "ids": .array([.string(threadId)])],
            as: GetResponse<EmailThread>.self)
        let get = builder.call(
            "Email/get",
            Args.get(accountId: accountId, idsFrom: thread.reference("/list/*/emailIds"), properties: properties),
            as: GetResponse<Email>.self)
        let response = try await client.send(builder)
        let emails: [Email]
        do {
            emails = try response.get(get).list
        } catch JMAPError.method(let error) where error.type == "requestTooLarge" {
            let ids = try response.get(thread).list.first?.emailIds ?? []
            emails = try await getEmails(ids, properties: properties)
        }
        guard let mailboxId else { return emails }
        return emails.filter { $0.isIn(mailboxId) }
    }

    /// One email with its body. `completeBodies` lifts the 1 MB cut: a
    /// draft opened for editing needs every byte, or saving it would cut it short.
    public func email(_ id: String, completeBodies: Bool = false) async throws -> Email? {
        var builder = RequestBuilder()
        var args = Args.get(accountId: accountId, ids: .array([.string(id)]), properties: Email.fullProperties)
        args.merge(Self.bodyArguments) { _, new in new }
        if completeBodies { args.removeValue(forKey: "maxBodyValueBytes") }
        let get = builder.call("Email/get", args, as: GetResponse<Email>.self)
        return try await client.send(builder).get(get).list.first
    }

    /// Email/get for any number of ids: split to the server's per-call limit,
    /// several calls to a request.
    private func getEmails(
        _ ids: [String], properties: [String], extra: [String: JSONValue] = [:]
    ) async throws -> [Email] {
        let core = await limits()
        let chunks = Self.chunks(ids, size: core.maxObjectsInGet)
        let perRequest = max(1, core.maxCallsInRequest)
        var emails: [Email] = []
        for start in stride(from: 0, to: chunks.count, by: perRequest) {
            var builder = RequestBuilder()
            var gets: [MethodCall<GetResponse<Email>>] = []
            for chunk in chunks[start..<min(start + perRequest, chunks.count)] {
                var args = Args.get(accountId: accountId, ids: .strings(chunk), properties: properties)
                args.merge(extra) { _, new in new }
                gets.append(builder.call("Email/get", args, as: GetResponse<Email>.self))
            }
            let response = try await client.send(builder)
            for get in gets { emails += try response.get(get).list }
        }
        return emails
    }

    func limits() async -> CoreCapabilities {
        (try? await client.currentEndpoints().session.core) ?? CoreCapabilities()
    }

    static func chunks(_ ids: [String], size: Int) -> [[String]] {
        let size = max(1, size)
        return stride(from: 0, to: ids.count, by: size).map { Array(ids[$0..<min($0 + size, ids.count)]) }
    }

    static let bodyArguments: [String: JSONValue] = [
        "bodyProperties": .strings(EmailBodyPart.properties),
        "fetchHTMLBodyValues": true,
        "fetchTextBodyValues": true,
        "maxBodyValueBytes": 1_000_000,
    ]

    // MARK: Changing emails

    public func setKeyword(_ keyword: String, to value: Bool, on emailIds: [String]) async throws {
        let path = "keywords/\(Self.pointerEscape(keyword))"
        try await update(emailIds) { _ in [path: value ? JSONValue.bool(true) : JSONValue.null] }
    }

    /// Moves out of `source` into `target`. Without a source the email ends up
    /// only in `target`.
    public func move(_ emailIds: [String], from source: String?, to target: String) async throws {
        try await update(emailIds) { _ in Self.movePatch(from: source, to: target) }
    }

    public func archive(_ emailIds: [String], from source: String?) async throws -> String {
        let archive = try await archiveMailbox()
        try await move(emailIds, from: source, to: archive.id)
        return archive.id
    }

    /// Moves to Trash; from Trash itself, deletes for good.
    /// Returns the trash mailbox id, or nil when the emails were destroyed.
    @discardableResult
    public func trash(_ emailIds: [String], from source: String?) async throws -> String? {
        let trash = try await requireMailbox(.trash)
        if source == trash.id {
            try await destroy(emailIds)
            return nil
        }
        try await move(emailIds, from: source, to: trash.id)
        return trash.id
    }

    /// Moves to Trash and never deletes: for a source worked out from the
    /// server rather than picked by the user, which may turn out to be
    /// Trash itself. Returns the trash mailbox id.
    public func moveToTrash(_ emailIds: [String], from source: String?) async throws -> String {
        let trash = try await requireMailbox(.trash)
        try await move(emailIds, from: source, to: trash.id)
        return trash.id
    }

    /// Stalwart trains its spam classifier when mail moves into Junk or gets
    /// `$junk`, so both happen together.
    public func markJunk(_ emailIds: [String], from source: String?) async throws -> String {
        let junk = try await requireMailbox(.junk)
        try await update(emailIds) { _ in
            var patch = Self.movePatch(from: source, to: junk.id)
            // `.null`, not `nil`: assigning nil would drop the key instead of
            // sending a JSON null that removes the keyword.
            patch["keywords/$junk"] = .bool(true)
            patch["keywords/$notjunk"] = .null
            return patch
        }
        return junk.id
    }

    /// Back to the inbox with `$notjunk`, which Stalwart learns as ham.
    public func markNotJunk(_ emailIds: [String], from source: String?) async throws -> String {
        let inbox = try await requireMailbox(.inbox)
        try await update(emailIds) { _ in
            var patch = Self.movePatch(from: source, to: inbox.id)
            patch["keywords/$notjunk"] = .bool(true)
            patch["keywords/$junk"] = .null
            return patch
        }
        return inbox.id
    }

    /// Undoes a move: back from `current` to `original`, with `keywords`
    /// (`$junk`, `$notjunk`) as they were on `before`.
    public func moveBack(_ before: [Email], from current: String, to original: String, keywords: [String])
        async throws
    {
        let byId = Dictionary(before.map { ($0.id, $0) }) { first, _ in first }
        try await update(before.map(\.id)) { id in
            Self.undoPatch(byId[id], from: current, to: original, keywords: keywords)
        }
    }

    static func undoPatch(_ before: Email?, from current: String, to original: String, keywords: [String])
        -> [String: JSONValue]
    {
        var patch = movePatch(from: current, to: original)
        // It was in that folder before the move as well: it stays there.
        if before?.mailboxIds[current] == true, current != original {
            patch = ["mailboxIds/\(pointerEscape(original))": true]
        }
        for name in keywords {
            patch["keywords/\(pointerEscape(name))"] = before?.keywords[name] == true ? .bool(true) : .null
        }
        return patch
    }

    public func destroy(_ emailIds: [String]) async throws {
        let size = await limits().maxObjectsInSet
        for chunk in Self.chunks(emailIds, size: size) {
            var builder = RequestBuilder()
            let set = builder.call(
                "Email/set", ["accountId": .string(accountId), "destroy": .strings(chunk)], as: SetResponse.self)
            let response = try await client.send(builder).get(set)
            // Gone already is fine; any other refusal among them is not.
            if let error = response.notDestroyed?.values.first(where: { $0.type != "notFound" }) {
                throw MailError.rejected(error)
            }
        }
    }

    static func movePatch(from source: String?, to target: String) -> [String: JSONValue] {
        guard let source, source != target else {
            return source == target ? [:] : ["mailboxIds": .idSet([target])]
        }
        return ["mailboxIds/\(pointerEscape(source))": nil, "mailboxIds/\(pointerEscape(target))": true]
    }

    /// JSON Pointer escaping (RFC 6901) for patch paths.
    static func pointerEscape(_ segment: String) -> String {
        segment.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
    }

    private func update(_ emailIds: [String], patch: (String) -> [String: JSONValue]) async throws {
        guard !emailIds.isEmpty else { return }
        var updates: [String: JSONValue] = [:]
        for id in emailIds {
            let p = patch(id)
            if !p.isEmpty { updates[id] = .object(p) }
        }
        guard !updates.isEmpty else { return }
        let size = await limits().maxObjectsInSet
        for chunk in Self.chunks(updates.keys.sorted(), size: size) {
            var batch: [String: JSONValue] = [:]
            for id in chunk { batch[id] = updates[id] }
            var builder = RequestBuilder()
            let set = builder.call(
                "Email/set", ["accountId": .string(accountId), "update": .object(batch)], as: SetResponse.self)
            let response = try await client.send(builder).get(set)
            // Gone already is fine; any other refusal among them is not.
            if let error = response.notUpdated?.values.first(where: { $0.type != "notFound" }) {
                throw MailError.rejected(error)
            }
        }
    }

    // MARK: Sending

    public func identities() async throws -> [Identity] {
        var builder = RequestBuilder(using: [Capability.mail, Capability.submission])
        let get = builder.call(
            "Identity/get", ["accountId": .string(accountId), "ids": nil], as: GetResponse<Identity>.self)
        return try await client.send(builder).get(get).list
    }

    /// Saves a draft in Drafts, replacing the previous version if any.
    /// Returns the new draft's id.
    @discardableResult
    public func saveDraft(_ message: OutgoingMessage, replacing previous: String?) async throws -> String {
        try await saveDraftReportingLeftover(message, replacing: previous).id
    }

    /// `saveDraft`, and the previous version if it could not be removed:
    /// the caller tries again later, or there are two copies in Drafts.
    public func saveDraftReportingLeftover(
        _ message: OutgoingMessage, replacing previous: String?
    ) async throws -> (id: String, leftover: String?) {
        let drafts = try await requireMailbox(.drafts)
        var builder = RequestBuilder()
        let set = builder.call(
            "Email/set",
            ["accountId": .string(accountId), "create": ["draft": Self.draftObject(message, mailboxId: drafts.id)]],
            as: SetResponse.self)
        let response = try await client.send(builder).get(set)
        if let error = response.notCreated?["draft"] { throw MailError.rejected(error) }
        guard let id = response.createdId("draft") else { throw JMAPError.missingResponse("Email/set") }
        // Not in the same Email/set: there a refused create would not stop the
        // destroy, and the old version would be gone with no new one.
        guard let previous else { return (id, nil) }
        do {
            try await destroy([previous])
            return (id, nil)
        } catch {
            return (id, previous)
        }
    }

    public enum SendOutcome: Sendable, Equatable {
        case sent
        /// An earlier try whose answer got lost had sent it already.
        /// `asWritten`: what went out is this message as it stands; false
        /// when it was changed since, and the changes have not gone out.
        case alreadySent(asWritten: Bool)
    }

    /// Whether a send that failed this way may still have gone out: the
    /// request reached the server, but the answer did not come back.
    public static func mayHaveSent(after error: Error) -> Bool {
        switch error {
        case MailError.notSubmitted(_, _, true): return true
        case is MailError: return false
        case let error as JMAPError:
            switch error {
            case .unauthorized, .method, .invalidSession: return false
            case .http(let status, _): return !(400..<500).contains(status) || status == 408
            default: return true
            }
        default: return true
        }
    }

    /// Creates the message and submits it in one request. On success the
    /// server moves it from Drafts to Sent and drops `$draft`; after that the
    /// original of a reply or forward gets `$answered` or `$forwarded`.
    ///
    /// `mayHaveSent`: an earlier try of this message (same `messageId`)
    /// may have gone out: one ended without an answer, or the message is a
    /// draft that already has a Message-ID. It is looked for in Sent first
    /// and not sent again if it is there; copies of it left in Drafts are
    /// replaced.
    @discardableResult
    public func send(
        _ message: OutgoingMessage, replacingDraft draftId: String?, mayHaveSent: Bool = false
    ) async throws -> SendOutcome {
        let drafts = try await requireMailbox(.drafts)
        let sent = try await requireMailbox(.sent)
        var leftovers: [String] = []
        if mayHaveSent, let messageId = message.messageId {
            let copies = try await copies(of: messageId, sent: sent.id, drafts: drafts.id)
            if let sentId = copies.sent {
                // Compared before anything is dropped: if the changes did not
                // go out, the draft that holds them stays.
                // Not readable to compare: taken as changed, so the drafts
                // stay rather than go with changes that may not have gone
                // out (#73).
                let asWritten =
                    try await email(sentId, completeBodies: true).map { Self.isSame(message, as: $0) } ?? false
                let older = copies.drafts.filter { $0 != draftId }
                let replaced = asWritten ? [draftId].compactMap { $0 } + older : older
                try? await tidyUp(after: message, destroying: replaced)
                return .alreadySent(asWritten: asWritten)
            }
            leftovers = copies.drafts.filter { $0 != draftId }
        }
        guard let identityId = try await identityId(for: message) else { throw MailError.noIdentity }

        var builder = RequestBuilder(using: [Capability.mail, Capability.submission])
        let create = builder.call(
            "Email/set",
            ["accountId": .string(accountId), "create": ["draft": Self.draftObject(message, mailboxId: drafts.id)]],
            as: SetResponse.self)

        let submit = builder.call(
            "EmailSubmission/set",
            [
                "accountId": .string(accountId),
                "create": [
                    "send": [
                        "identityId": .string(identityId),
                        // No envelope: the server builds it from From, To, Cc and Bcc.
                        "emailId": "#draft",
                    ]
                ],
                "onSuccessUpdateEmail": [
                    "#send": [
                        "mailboxIds/\(Self.pointerEscape(drafts.id))": nil,
                        "mailboxIds/\(Self.pointerEscape(sent.id))": true,
                        "keywords/$draft": nil,
                    ]
                ],
            ],
            as: SetResponse.self)

        let response = try await client.send(builder)
        let created = try response.get(create)
        if let error = created.notCreated?["draft"] { throw MailError.rejected(error) }
        // Not sent: the new version stays in Drafts, and the composer takes
        // its id so the next try or save replaces it instead of adding one.
        let draft = created.createdId("draft")
        var failure: MailError?
        do {
            let submitted = try response.get(submit)
            if let error = submitted.notCreated?["send"] {
                failure = .notSubmitted(
                    reason: error.description ?? String(localized: "服务器没有发出这封邮件（\(error.type)）"), draftId: draft)
            }
        } catch {
            // The submission's answer is missing or unreadable: it may well
            // have gone out, so the next try looks before sending (#73).
            failure = .notSubmitted(reason: error.localizedDescription, draftId: draft, unconfirmed: true)
        }

        // Tidy up only now that the new version exists: drop the draft it
        // replaces and, once sent, mark the original of a reply or forward.
        // A rejected message must not leave the original marked answered.
        let replaced = draft == nil ? [] : [draftId].compactMap { $0 } + leftovers
        // Best effort: what matters (sent, or kept in Drafts) already happened.
        try? await tidyUp(after: failure == nil ? message : nil, destroying: replaced)
        if let failure { throw failure }
        return .sent
    }

    /// Whether a sent email is this message as written: the same sender,
    /// subject, recipients, text and number of files.
    static func isSame(_ message: OutgoingMessage, as email: Email) -> Bool {
        func addresses(_ list: [EmailAddress]?) -> Set<String> {
            Set((list ?? []).map { $0.email.lowercased() }.filter { !$0.isEmpty })
        }
        func text(_ value: String) -> String {
            value.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // The server hands back a parsed subject: outer spaces dropped,
        // runs of them folded.
        func subject(_ value: String?) -> String {
            (value ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        // Stalwart keeps Bcc on the sent copy (checked on 1.2.4).
        return addresses(email.from) == addresses([message.from])
            && subject(email.subject) == subject(message.subject)
            && addresses(email.to) == addresses(message.to)
            && addresses(email.cc) == addresses(message.cc)
            && addresses(email.bcc) == addresses(message.bcc)
            && text(ReplyComposer.plainText(of: email)) == text(message.body)
            && files(email.attachments ?? [], skipping: { $0.isInline && $0.cid != nil })
                == files(message.attachments, skipping: { !sendsAsAttachment($0, of: message) })
    }

    /// Content-IDs (as `MessageRenderer.cidKey` reads them) of the files the
    /// kept HTML shows: these go out inline.
    static func inlineCids(of message: OutgoingMessage) -> Set<String> {
        guard !message.losesFormatting, let html = message.originalHTML else { return [] }
        let keys = message.attachments.compactMap { MessageRenderer.cidKey($0.cid) }
        let urls = Dictionary(keys.map { ($0, "") }, uniquingKeysWith: { first, _ in first })
        return MessageRenderer.replacingCids(in: html, with: urls).1
    }

    /// Whether `draftObject` sends a file as a plain attachment: not
    /// inline under the HTML, and not dropped with it.
    private static func sendsAsAttachment(_ part: EmailBodyPart, of message: OutgoingMessage) -> Bool {
        guard part.blobId != nil else { return false }
        let inline = MessageRenderer.cidKey(part.cid).map(inlineCids(of: message).contains) ?? false
        return !inline && !message.isHTMLImage(part)
    }

    /// Attachments by name and size: one swapped for another of the same
    /// count still counts as a change. Images shown inline are not counted
    /// on either side: each side by the same rule as it goes out.
    private static func files(_ parts: [EmailBodyPart], skipping: (EmailBodyPart) -> Bool) -> [String] {
        parts.filter { !skipping($0) }.map { "\($0.name ?? "")|\($0.size)" }.sorted()
    }

    /// Drops drafts a send replaced and marks the original of a sent reply
    /// or forward (`sent`; nil when the message did not go out).
    private func tidyUp(after sent: OutgoingMessage?, destroying replaced: [String]) async throws {
        var cleanup: [String: JSONValue] = ["accountId": .string(accountId)]
        if !replaced.isEmpty { cleanup["destroy"] = .strings(replaced) }
        if let sent {
            var marks: [String: JSONValue] = [:]
            if let replied = sent.replyingTo { marks[replied] = ["keywords/$answered": true] }
            if let forwarded = sent.forwarding { marks[forwarded] = ["keywords/$forwarded": true] }
            if !marks.isEmpty { cleanup["update"] = .object(marks) }
        }
        guard cleanup.count > 1 else { return }
        var followUp = RequestBuilder()
        followUp.call("Email/set", cleanup)
        _ = try await client.send(followUp)
    }

    /// Copies of a message by Message-ID: one that went out (in Sent, or
    /// moved on to the archive by the user or a rule), and the ones left in
    /// Drafts. Paged through, newest first, so a busy Sent folder doesn't
    /// hide it past the first page (#73). Sent and Drafts are looked through
    /// apart from the archive, so a busy archive doesn't use up the pages.
    /// Not a header search: the search index lags behind a message sent a
    /// moment ago.
    func copies(of messageId: String, sent: String, drafts: String) async throws -> (sent: String?, drafts: [String]) {
        var groups = [[sent, drafts]]
        if let archive = mailbox(role: .archive)?.id, archive != sent, archive != drafts { groups.append([archive]) }
        // Within the server's Email/get limit: the ids go to one call.
        let pageSize = max(1, min(100, await limits().maxObjectsInGet))
        var sentCopy: String?
        var draftCopies: [String] = []
        for places in groups where sentCopy == nil {
            let filter: JSONValue = places.count == 1
                ? ["inMailbox": .string(places[0])]
                : ["operator": "OR", "conditions": .array(places.map { ["inMailbox": .string($0)] })]
            for page in 0..<10 {
                var builder = RequestBuilder()
                let query = builder.call(
                    "Email/query",
                    [
                        "accountId": .string(accountId),
                        "filter": filter,
                        "sort": [["property": "receivedAt", "isAscending": false]],
                        "position": .int(page * pageSize),
                        "limit": .int(pageSize),
                    ],
                    as: QueryResponse.self)
                let get = builder.call(
                    "Email/get",
                    Args.get(
                        accountId: accountId, idsFrom: query.reference("/ids"),
                        properties: ["id", "mailboxIds", "messageId", "keywords"]),
                    as: GetResponse<Email>.self)
                let response = try await client.send(builder)
                let ids = try response.get(query).ids
                let found = try response.get(get).list.filter { $0.messageId?.contains(messageId) == true }
                for email in found {
                    if email.isIn(drafts) {
                        if !draftCopies.contains(email.id) { draftCopies.append(email.id) }
                    } else if sentCopy == nil, email.keywords[Keyword.draft] != true {
                        // A draft moved to the archive was never sent.
                        sentCopy = email.id
                    }
                }
                if sentCopy != nil || ids.count < pageSize { break }
            }
        }
        return (sentCopy, draftCopies)
    }

    private func identityId(for message: OutgoingMessage) async throws -> String? {
        if let id = message.identityId { return id }
        let all = try await identities()
        return all.first { $0.email.caseInsensitiveCompare(message.from.email) == .orderedSame }?.id ?? all.first?.id
    }

    static func draftObject(_ message: OutgoingMessage, mailboxId: String) -> JSONValue {
        func addresses(_ list: [EmailAddress]) -> JSONValue {
            .array(
                list.filter { !$0.email.isEmpty }.map { address in
                    var object: [String: JSONValue] = ["email": .string(address.email)]
                    if let name = address.name, !name.isEmpty { object["name"] = .string(name) }
                    return .object(object)
                })
        }
        var draft: [String: JSONValue] = [
            "mailboxIds": .idSet([mailboxId]),
            "keywords": ["$draft": true, "$seen": true],
            "from": addresses([message.from]),
            "subject": .string(message.subject),
            "textBody": [["partId": "text", "type": "text/plain"]],
            "bodyValues": ["text": ["value": .string(message.body)]],
        ]
        if let html = message.originalHTML, !message.losesFormatting {
            draft["htmlBody"] = [["partId": "html", "type": "text/html"]]
            draft["bodyValues"] = [
                "text": ["value": .string(message.body)], "html": ["value": .string(html)],
            ]
        }
        if !message.to.isEmpty { draft["to"] = addresses(message.to) }
        if !message.cc.isEmpty { draft["cc"] = addresses(message.cc) }
        if !message.bcc.isEmpty { draft["bcc"] = addresses(message.bcc) }
        if let inReplyTo = message.inReplyTo, !inReplyTo.isEmpty { draft["inReplyTo"] = .strings(inReplyTo) }
        if let references = message.references, !references.isEmpty { draft["references"] = .strings(references) }
        if let messageId = message.messageId { draft["messageId"] = .strings([messageId]) }
        // Files already on the server go by blob id; nothing is uploaded again.
        // With the HTML kept, the images it shows by Content-ID stay inline
        // under that ID; otherwise every file is a plain attachment.
        // Read as the reader reads them: any case, percent-encoded or not.
        let inlineCids = Self.inlineCids(of: message)
        let files = message.attachments.compactMap { part -> JSONValue? in
            guard let blobId = part.blobId else { return nil }
            // Shown by the HTML only: gone with it.
            if message.isHTMLImage(part), !(MessageRenderer.cidKey(part.cid).map(inlineCids.contains) ?? false) {
                return nil
            }
            var file: [String: JSONValue] = [
                "blobId": .string(blobId), "type": .string(part.type), "disposition": "attachment",
            ]
            if let cid = MessageRenderer.cidKey(part.cid), inlineCids.contains(cid) {
                file["disposition"] = "inline"
                file["cid"] = .string(part.cid!.trimmingCharacters(in: CharacterSet(charactersIn: "<> ")))
            }
            if let name = part.name, !name.isEmpty { file["name"] = .string(name) }
            return .object(file)
        }
        if !files.isEmpty { draft["attachments"] = .array(files) }
        return .object(draft)
    }

    // MARK: Blobs, quota, push

    /// A file to attach: uploaded now, and sent by its blob id. No more
    /// at once than the server takes (`maxConcurrentUpload`); the rest wait
    /// their turn instead of being turned away.
    public func upload(_ data: Data, name: String, type: String) async throws -> EmailBodyPart {
        let core = await limits()
        guard data.count <= core.maxSizeUpload else { throw MailError.tooLarge(limit: core.maxSizeUpload) }
        await takeUploadSlot(max(1, core.maxConcurrentUpload))
        defer { freeUploadSlot() }
        let uploaded = try await client.upload(data, contentType: type, accountId: accountId)
        return EmailBodyPart(
            blobId: uploaded.blobId, size: uploaded.size, name: name, type: type, disposition: "attachment")
    }

    /// The largest file the server takes, to check before reading one.
    public func uploadLimit() async -> Int {
        await limits().maxSizeUpload
    }

    private var uploadsRunning = 0
    private var uploadsWaiting: [CheckedContinuation<Void, Never>] = []

    private func takeUploadSlot(_ limit: Int) async {
        if uploadsRunning < limit {
            uploadsRunning += 1
            return
        }
        // Handed the slot of an upload that finished.
        await withCheckedContinuation { uploadsWaiting.append($0) }
    }

    private func freeUploadSlot() {
        if uploadsWaiting.isEmpty {
            uploadsRunning -= 1
        } else {
            uploadsWaiting.removeFirst().resume()
        }
    }

    public func blob(_ part: EmailBodyPart) async throws -> Data {
        guard let blobId = part.blobId else { throw JMAPError.missingResponse("blobId") }
        return try await client.download(
            accountId: accountId, blobId: blobId, name: part.name ?? "attachment", type: part.type)
    }

    public func blob(id blobId: String, name: String, type: String) async throws -> Data {
        try await client.download(accountId: accountId, blobId: blobId, name: name, type: type)
    }

    public func quotas() async throws -> [Quota] {
        // The session again if a state change dropped it, not an empty one.
        guard try await client.currentEndpoints().session.supports(Capability.quota) else { return [] }
        var builder = RequestBuilder(using: [Capability.quota])
        let get = builder.call("Quota/get", ["accountId": .string(accountId), "ids": nil], as: GetResponse<Quota>.self)
        return try await client.send(builder).get(get).list
    }

    public func stateChanges() async throws -> AsyncThrowingStream<StateChange, Error> {
        try await client.stateChanges()
    }
}
