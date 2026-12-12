import Foundation
import JMAP

/// What the app shows before the network answers: the mailbox list and the
/// first page of each mailbox the user has opened. Bodies are not cached.
public struct MailSnapshot: Codable, Sendable, Equatable {
    public var mailboxes: [Mailbox]
    public var pages: [String: EmailPage]
    public var savedAt: Date
    /// The account's hidden addresses ever seen, lowercased, so a reply to
    /// mail sent to one goes out from it before (or without) the server
    /// listing them again: offline, right after launch, once deleted.
    public var hiddenAddresses: [String]

    public init(
        mailboxes: [Mailbox] = [], pages: [String: EmailPage] = [:], savedAt: Date = Date(),
        hiddenAddresses: [String] = []
    ) {
        self.mailboxes = mailboxes
        self.pages = pages
        self.savedAt = savedAt
        self.hiddenAddresses = hiddenAddresses
    }

    /// Lenient, so a cache written by an older version still loads.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mailboxes = try c.decodeIfPresent([Mailbox].self, forKey: .mailboxes) ?? []
        pages = try c.decodeIfPresent([String: EmailPage].self, forKey: .pages) ?? [:]
        savedAt = try c.decodeIfPresent(Date.self, forKey: .savedAt) ?? Date(timeIntervalSince1970: 0)
        hiddenAddresses = try c.decodeIfPresent([String].self, forKey: .hiddenAddresses) ?? []
    }
}

/// One JSON file per account. Writes happen off the main thread, latest wins.
public final class MailCache: @unchecked Sendable {
    private let fileURL: URL
    private let queue = DispatchQueue(label: "one.darker.keel.cache", qos: .utility)

    public init(directory: URL, accountId: UUID) {
        fileURL = directory.appending(path: "cache-\(accountId.uuidString).json")
    }

    public func load() -> MailSnapshot? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JMAPCoding.decoder.decode(MailSnapshot.self, from: data)
    }

    public func save(_ snapshot: MailSnapshot) {
        let url = fileURL
        queue.async {
            guard let data = try? JMAPCoding.encoder.encode(snapshot) else { return }
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            #if os(iOS)
                try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
                try? data.write(to: url, options: [.atomic])
            #endif
        }
    }

    public func clear() {
        let url = fileURL
        queue.async { try? FileManager.default.removeItem(at: url) }
    }
}
