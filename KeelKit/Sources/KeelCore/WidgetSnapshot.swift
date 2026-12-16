import Foundation
import JMAP

/// What the home-screen widget shows: the inbox of the account on screen,
/// written by the app whenever it changes. The widget never connects.
public struct WidgetSnapshot: Codable, Sendable, Equatable {
    public struct Message: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        public var sender: String
        public var subject: String
        public var receivedAt: Date
        public var isUnread: Bool
        public var isFlagged: Bool
        public var hasAttachment: Bool

        public init(
            id: String, sender: String, subject: String, receivedAt: Date, isUnread: Bool, isFlagged: Bool,
            hasAttachment: Bool
        ) {
            self.id = id
            self.sender = sender
            self.subject = subject
            self.receivedAt = receivedAt
            self.isUnread = isUnread
            self.isFlagged = isFlagged
            self.hasAttachment = hasAttachment
        }

        public init(_ email: Email) {
            self.init(
                id: email.id,
                sender: email.from?.first?.displayName ?? String(localized: "无发件人"),
                subject: email.subject.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "无主题"),
                receivedAt: email.receivedAt,
                isUnread: !email.isSeen,
                isFlagged: email.isFlagged,
                hasAttachment: email.hasAttachment)
        }
    }

    /// Nil when signed out.
    public var accountId: UUID?
    public var accountEmail: String
    public var unread: Int
    /// Newest first, at most `limit`.
    public var messages: [Message]

    /// The most a widget shows (the large one).
    public static let limit = 6
    /// The widget's kind, for reloading its timeline.
    public static let kind = "inbox"

    public static let signedOut = WidgetSnapshot(accountId: nil, accountEmail: "", unread: 0, messages: [])

    public init(accountId: UUID?, accountEmail: String, unread: Int, messages: [Message]) {
        self.accountId = accountId
        self.accountEmail = accountEmail
        self.unread = unread
        self.messages = messages
    }

    /// From the inbox and its first page, as the message list has them.
    public init(accountId: UUID, accountEmail: String, inbox: Mailbox?, page: EmailPage?) {
        self.init(
            accountId: accountId, accountEmail: accountEmail, unread: inbox?.unreadEmails ?? 0,
            messages: (page?.emails ?? []).prefix(Self.limit).map(Message.init))
    }

    public var isSignedIn: Bool { accountId != nil }
}

/// Where the widget's snapshot lives: a file in the app group both share.
public struct WidgetStore: Sendable {
    public let fileURL: URL

    public init(directory: URL) {
        fileURL = directory.appending(path: "widget.json")
    }

    /// Nil when the app group isn't there (a build signed without it).
    public static func shared() -> WidgetStore? {
        AppGroup.containerURL.map(WidgetStore.init(directory:))
    }

    public func load() -> WidgetSnapshot? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JMAPCoding.decoder.decode(WidgetSnapshot.self, from: data)
    }

    public func save(_ snapshot: WidgetSnapshot) throws {
        let data = try JMAPCoding.encoder.encode(snapshot)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
            // The widget reads it on a locked phone, after the first unlock.
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
            try data.write(to: fileURL, options: [.atomic])
        #endif
        // Addresses, senders and subjects: kept out of iCloud and computer
        // backups like the mail cache (#73). Set after each write, since an
        // atomic write puts a new file in place.
        var url = fileURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}

/// The app group the app and its widget share. Its name is not always the
/// one in the entitlements: AltStore and SideStore sign with the user's
/// own Apple ID and append its team ID, recording the new names in
/// `ALTAppGroups` in Info.plist. So: the configured name, then those, then
/// whatever the provisioning profile grants, first one iOS opens.
public enum AppGroup {
    public static let configured = "group.one.darker.keel"

    public static let containerURL: URL? = {
        for id in candidates(
            configured: configured, infoGroups: infoGroups(), provisioned: provisionedGroups())
        {
            if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id) {
                return url
            }
        }
        return nil
    }()

    /// In order of preference, without repeats. Of the profile's groups,
    /// only those that are a renamed `configured`.
    public static func candidates(configured: String, infoGroups: [String], provisioned: [String]) -> [String] {
        var seen = Set<String>()
        let related = provisioned.filter { $0.hasPrefix(configured) }
        return ([configured] + infoGroups + related).filter { seen.insert($0).inserted }
    }

    /// The groups in a provisioning profile. It is CMS-signed; the plist
    /// inside is plain text between `<?xml` and `</plist>`.
    public static func groups(inProfile data: Data) -> [String] {
        guard let start = data.range(of: Data("<?xml".utf8)),
            let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
            let plist = try? PropertyListSerialization.propertyList(
                from: data.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any],
            let entitlements = plist["Entitlements"] as? [String: Any]
        else { return [] }
        return entitlements["com.apple.security.application-groups"] as? [String] ?? []
    }

    /// This bundle and, from the widget, the app around it.
    private static var bundleURLs: [URL] {
        let own = Bundle.main.bundleURL
        guard own.pathExtension == "appex" else { return [own] }
        // Keel.app/PlugIns/KeelWidget.appex
        return [own, own.deletingLastPathComponent().deletingLastPathComponent()]
    }

    private static func infoGroups() -> [String] {
        bundleURLs.flatMap { url -> [String] in
            let info = url == Bundle.main.bundleURL ? Bundle.main.infoDictionary : Bundle(url: url)?.infoDictionary
            return info?["ALTAppGroups"] as? [String] ?? []
        }
    }

    private static func provisionedGroups() -> [String] {
        bundleURLs.flatMap { url in
            (try? Data(contentsOf: url.appending(path: "embedded.mobileprovision"))).map(groups(inProfile:)) ?? []
        }
    }
}
