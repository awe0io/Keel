import Foundation
import Testing

import JMAP
import KeelCore

/// Runs against a real Stalwart started by `scripts/dev-stalwart.sh`.
/// Skipped unless KEEL_STALWART_URL is set (CI sets it).
enum LiveServer {
    static let baseURL = ProcessInfo.processInfo.environment["KEEL_STALWART_URL"].flatMap(URL.init(string:))
    static let credentials: (String, String) = {
        let pair = ProcessInfo.processInfo.environment["KEEL_STALWART_ADMIN"] ?? "admin:keel-dev-pass"
        let parts = pair.split(separator: ":", maxSplits: 1).map(String.init)
        return (parts.first ?? "admin", parts.count > 1 ? parts[1] : "")
    }()
    static var isAvailable: Bool { baseURL != nil }

    static func client(password: String? = nil) -> JMAPClient {
        JMAPClient(
            sessionURL: baseURL!.appending(path: "jmap/session"),
            authenticator: BasicAuthenticator(username: credentials.0, password: password ?? credentials.1))
    }

    static func mail() async throws -> MailService {
        let client = client()
        let session = try await client.fetchSession()
        return MailService(client: client, accountId: try #require(session.mailAccountId))
    }

    /// Imports one message into the inbox and returns its id.
    static func importMessage(_ mail: MailService, subject: String) async throws -> String {
        let raw = """
            From: Live Test <live@example.org>\r
            To: tester@example.org\r
            Subject: \(subject)\r
            Message-ID: <\(UUID().uuidString)@example.org>\r
            Date: Thu, 10 Dec 2026 09:00:00 +0000\r
            Content-Type: text/plain; charset=utf-8\r
            \r
            Body of \(subject).\r

            """
        let upload = try await mail.client.upload(Data(raw.utf8), contentType: "message/rfc822", accountId: mail.accountId)
        let inbox = try #require(try await mail.fetchMailboxes().first { $0.role == "inbox" })
        var builder = RequestBuilder()
        let call = builder.call(
            "Email/import",
            [
                "accountId": .string(mail.accountId),
                "emails": ["m": ["blobId": .string(upload.blobId), "mailboxIds": .idSet([inbox.id])]],
            ],
            as: SetResponse.self)
        let response = try await mail.client.send(builder).get(call)
        return try #require(response.createdId("m"))
    }
}

@Suite("Live Stalwart", .enabled(if: LiveServer.isAvailable), .serialized)
struct StalwartTests {
    @Test func discoversTheServerWithoutCredentials() async throws {
        let server = try await ServerDiscovery().probe(try #require(LiveServer.baseURL))
        #expect(server.isStalwart)
        #expect(server.oauth?.supportsKeelSignIn == true)
    }

    @Test func registersAnOAuthClient() async throws {
        let base = try #require(LiveServer.baseURL)
        let client = OAuthClient()
        let metadata = try await client.metadata(for: base)
        let clientId = try await client.register(with: metadata)
        #expect(clientId.hasPrefix("swc1."))
    }

    @Test func rejectsAWrongPassword() async throws {
        await #expect(throws: JMAPError.unauthorized) {
            try await LiveServer.client(password: "definitely-wrong").fetchSession()
        }
    }

    @Test func listsReadsAndMovesMail() async throws {
        let mail = try await LiveServer.mail()
        let subject = "Keel live \(UUID().uuidString.prefix(8))"
        let id = try await LiveServer.importMessage(mail, subject: subject)
        let mailboxes = try await mail.fetchMailboxes()
        let inbox = try #require(mailboxes.first { $0.role == "inbox" })

        let page = try await mail.emails(in: inbox.id)
        let row = try #require(page.emails.first { $0.id == id })
        #expect(row.subject == subject)
        #expect(!row.isSeen)

        try await mail.setKeyword(Keyword.seen, to: true, on: [id])
        try await mail.setKeyword(Keyword.flagged, to: true, on: [id])
        let read = try #require(try await mail.email(id))
        #expect(read.isSeen)
        #expect(read.isFlagged)
        #expect(MessageRenderer.render(read, allowRemoteContent: false).html.contains("Body of \(subject)."))

        // Spam training the Stalwart way, then back.
        let junk = try await mail.markJunk([id], from: inbox.id)
        var moved = try #require(try await mail.email(id))
        #expect(moved.mailboxIds == [junk: true])
        #expect(moved.has(Keyword.junk))
        _ = try await mail.markNotJunk([id], from: junk)
        moved = try #require(try await mail.email(id))
        #expect(moved.mailboxIds == [inbox.id: true])
        #expect(moved.has(Keyword.notJunk))
        #expect(!moved.has(Keyword.junk))

        // Stalwart has no archive mailbox until the first archive.
        let archive = try await mail.archive([id], from: inbox.id)
        moved = try #require(try await mail.email(id))
        #expect(moved.mailboxIds == [archive: true])

        let trash = try await mail.trash([id], from: archive)
        #expect(trash != nil)
        try await mail.trash([id], from: trash)
        #expect(try await mail.email(id) == nil)
    }

    @Test func savesDrafts() async throws {
        let mail = try await LiveServer.mail()
        let message = OutgoingMessage(
            from: EmailAddress(name: "Keel", email: "tester@example.org"),
            to: [EmailAddress(email: "alice@example.org")], subject: "Draft", body: "第一版")
        let first = try await mail.saveDraft(message, replacing: nil)
        var second = message
        second.body = "第二版"
        let replaced = try await mail.saveDraft(second, replacing: first)
        #expect(try await mail.email(first) == nil)
        let draft = try #require(try await mail.email(replaced))
        #expect(draft.isDraft)
        #expect(ReplyComposer.plainText(of: draft).contains("第二版"))
        try await mail.destroy([replaced])
    }

    @Test func savesAttachmentsByBlobId() async throws {
        let mail = try await LiveServer.mail()
        let pdf = Data("%PDF-1.4 keel".utf8)
        let upload = try await mail.client.upload(pdf, contentType: "application/pdf", accountId: mail.accountId)
        let message = OutgoingMessage(
            from: EmailAddress(name: "Keel", email: "tester@example.org"),
            to: [EmailAddress(email: "alice@example.org")], subject: "Fwd: invoice", body: "见附件",
            attachments: [EmailBodyPart(blobId: upload.blobId, size: pdf.count, name: "invoice.pdf", type: "application/pdf")])
        let id = try await mail.saveDraft(message, replacing: nil)
        let draft = try #require(try await mail.email(id))
        #expect(draft.attachments?.map(\.name) == ["invoice.pdf"])
        // Opened again in the composer, the file is still there.
        #expect(ReplyComposer.resume(draft, identities: []).attachments.map(\.name) == ["invoice.pdf"])
        try await mail.destroy([id])
    }

    @Test func pushesStateChanges() async throws {
        let mail = try await LiveServer.mail()
        let received = try await withThrowingTaskGroup(of: Bool.self) { group in
            // Stalwart sends nothing on a new EventSource connection until the
            // first change or ping, and URLSession only hands over the response
            // once body bytes arrive. So connect in one task and make changes
            // from another instead of waiting for stateChanges() first.
            group.addTask {
                let stream = try await mail.stateChanges()
                for try await change in stream where change.changed[mail.accountId] != nil {
                    return true
                }
                return false
            }
            group.addTask {
                // The first change can land before the subscription exists, so
                // keep making changes until the stream reports one.
                for attempt in 1...8 {
                    try await Task.sleep(for: .seconds(1))
                    _ = try await LiveServer.importMessage(mail, subject: "push \(attempt)")
                }
                try await Task.sleep(for: .seconds(5))
                return false
            }
            let first = try await group.next() ?? false
            group.cancelAll()
            return first
        }
        #expect(received)
    }
}
