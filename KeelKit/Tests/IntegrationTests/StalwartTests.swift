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
    static func importMessage(
        _ mail: MailService, subject: String, to recipient: String = "tester@example.org"
    ) async throws -> String {
        let raw = """
            From: Live Test <live@example.org>\r
            To: \(recipient)\r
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
        // A source worked out from the server can be Trash itself: that
        // move leaves the email there, it never deletes.
        #expect(try await mail.moveToTrash([id], from: trash) == trash)
        #expect(try #require(try await mail.email(id)).mailboxIds == [try #require(trash): true])
        try await mail.trash([id], from: trash)
        #expect(try await mail.email(id) == nil)
    }

    /// The temporary addresses' folder: made once, found again after, and
    /// mail moves in and on to the trash, as when its address is gone.
    @Test func filesTemporaryMailInItsOwnFolder() async throws {
        let mail = try await LiveServer.mail()
        let id = try await LiveServer.importMessage(mail, subject: "Keel temp \(UUID().uuidString.prefix(8))")
        let inbox = try #require(try await mail.fetchMailboxes().first { $0.role == "inbox" })
        let folder = try await mail.temporaryMailbox()
        #expect(folder.name == TempMail.folderName)
        #expect(try await mail.temporaryMailbox().id == folder.id)
        try await mail.move([id], from: inbox.id, to: folder.id)
        #expect(try #require(try await mail.email(id)).mailboxIds == [folder.id: true])
        let trash = try #require(try await mail.trash([id], from: nil))
        #expect(try #require(try await mail.email(id)).mailboxIds == [trash: true])
        try await mail.destroy([id])
    }

    @Test func filtersMailboxByUnreadFlaggedAndAttachments() async throws {
        let mail = try await LiveServer.mail()
        let mailboxes = try await mail.fetchMailboxes()
        let inbox = try #require(mailboxes.first { $0.role == "inbox" })
        let tag = UUID().uuidString.prefix(8)

        let unreadId = try await LiveServer.importMessage(mail, subject: "Unread \(tag)")
        let flaggedId = try await LiveServer.importMessage(mail, subject: "Flagged \(tag)")
        try await mail.setKeyword(Keyword.seen, to: true, on: [flaggedId])
        try await mail.setKeyword(Keyword.flagged, to: true, on: [flaggedId])

        let rawWithAttachment = """
            From: Live Test <live@example.org>\r
            To: tester@example.org\r
            Subject: Attachment \(tag)\r
            Message-ID: <\(UUID().uuidString)@example.org>\r
            Date: Thu, 10 Dec 2026 09:05:00 +0000\r
            MIME-Version: 1.0\r
            Content-Type: multipart/mixed; boundary="keel-b"\r
            \r
            --keel-b\r
            Content-Type: text/plain; charset=utf-8\r
            \r
            See attached.\r
            --keel-b\r
            Content-Type: application/pdf; name="note.pdf"\r
            Content-Disposition: attachment; filename="note.pdf"\r
            \r
            %PDF-1.4\r
            --keel-b--\r

            """
        let upload = try await mail.client.upload(
            Data(rawWithAttachment.utf8), contentType: "message/rfc822", accountId: mail.accountId)
        var builder = RequestBuilder()
        let imp = builder.call(
            "Email/import",
            [
                "accountId": .string(mail.accountId),
                "emails": [
                    "m": [
                        "blobId": .string(upload.blobId),
                        "mailboxIds": .idSet([inbox.id]),
                        "keywords": [Keyword.seen: true],
                    ]
                ],
            ],
            as: SetResponse.self)
        let attachmentId = try #require(try await mail.client.send(builder).get(imp).createdId("m"))

        let unread = Set(try await mail.emails(in: inbox.id, filter: .unread).emails.map(\.id))
        #expect(unread.contains(unreadId))
        #expect(!unread.contains(flaggedId))
        #expect(!unread.contains(attachmentId))

        let flagged = Set(try await mail.emails(in: inbox.id, filter: .flagged).emails.map(\.id))
        #expect(flagged.contains(flaggedId))
        #expect(!flagged.contains(unreadId))

        let attachments = Set(try await mail.emails(in: inbox.id, filter: .attachments).emails.map(\.id))
        #expect(attachments.contains(attachmentId))
        #expect(!attachments.contains(unreadId))

        try? await mail.destroy([unreadId, flaggedId, attachmentId])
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

extension LiveServer {
    /// The ordinary account `scripts/demo-account.py` adds, as
    /// `KEEL_STALWART_USER=address:password`. The recovery admin is not a
    /// real account: it cannot have app passwords.
    static let user: (String, String)? = ProcessInfo.processInfo.environment["KEEL_STALWART_USER"].map { pair in
        let parts = pair.split(separator: ":", maxSplits: 1).map(String.init)
        return (parts[0], parts.count > 1 ? parts[1] : "")
    }

    static func userClient(password: String? = nil) throws -> JMAPClient {
        let user = try #require(user)
        return JMAPClient(
            sessionURL: baseURL!.appending(path: "jmap/session"),
            authenticator: BasicAuthenticator(username: user.0, password: password ?? user.1))
    }

    static func userMail() async throws -> MailService {
        let client = try userClient()
        let session = try await client.fetchSession()
        return MailService(client: client, accountId: try #require(session.mailAccountId))
    }
}

@Suite("Live Stalwart: server settings", .enabled(if: LiveServer.isAvailable && LiveServer.user != nil), .serialized)
struct LiveServerSettingsTests {
    @Test func offersTheSettingsToAnOrdinaryAccount() async throws {
        let mail = try await LiveServer.userMail()
        #expect(await mail.serverFeatures() == ServerFeatures(vacation: true, management: true))
    }

    /// Signed in through the browser, the token carries scopes: without
    /// Stalwart's own the session has no `urn:stalwart:jmap`, so no rules,
    /// app passwords or admin. The login page's JSON call stands in for the
    /// browser.
    @Test func offersTheSettingsAfterAnOAuthSignIn() async throws {
        let base = try #require(LiveServer.baseURL)
        let user = try #require(LiveServer.user)
        let oauth = OAuthClient()
        let metadata = try await oauth.metadata(for: base)
        let clientId = try await oauth.register(with: metadata)
        let pkce = PKCE.generate()
        let url = oauth.authorizationURL(
            metadata: metadata, clientId: clientId, pkce: pkce, state: "s1", loginHint: user.0)

        var login = URLRequest(url: base.appending(path: "api/auth"))
        login.httpMethod = "POST"
        login.setValue("application/json", forHTTPHeaderField: "Content-Type")
        login.httpBody = try JSONSerialization.data(withJSONObject: [
            "type": "authCode", "accountName": user.0, "accountSecret": user.1,
            "query": try #require(url.query(percentEncoded: true)), "consent": true,
        ])
        let (data, _) = try await URLSession.shared.data(for: login)
        let reply = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let location = try #require(reply["location"] as? String, "login replied \(reply)")
        let code = try OAuthClient.code(from: try #require(URL(string: location)), state: "s1", issuer: metadata.issuer)
        let tokens = try await oauth.exchange(code: code, pkce: pkce, clientId: clientId, metadata: metadata)

        let client = JMAPClient(
            sessionURL: base.appending(path: "jmap/session"),
            authenticator: BearerAuthenticator(token: tokens.accessToken))
        let session = try await client.fetchSession()
        let mail = MailService(client: client, accountId: try #require(session.mailAccountId))
        #expect(await mail.serverFeatures() == ServerFeatures(vacation: true, management: true))
    }

    @Test func savesTheVacationResponse() async throws {
        let mail = try await LiveServer.userMail()
        var vacation = try await mail.vacationResponse()
        vacation.isEnabled = true
        vacation.subject = "休假中"
        vacation.textBody = "12 月 20 日回来，急事请找周宁。"
        vacation.toDate = Date(timeIntervalSince1970: 1_800_000_000)
        try await mail.setVacationResponse(vacation)
        var saved = try await mail.vacationResponse()
        #expect(saved == vacation)

        saved.isEnabled = false
        saved.toDate = nil
        try await mail.setVacationResponse(saved)
        let cleared = try await mail.vacationResponse()
        #expect(!cleared.isEnabled)
        #expect(cleared.toDate == nil)
        #expect(cleared.subject == "休假中")
    }

    @Test func createsEditsAndDeletesRules() async throws {
        let mail = try await LiveServer.userMail()
        let inbox = try #require(try await mail.fetchMailboxes().first { $0.role == "inbox" })
        var form = SimpleRule(
            name: "账单", field: .from, match: .contains, value: "billing@example.net", moveTo: inbox.id,
            markRead: true)
        let id = try await mail.saveMailRule(form.rule(existing: nil, position: 0), isNew: true)
        let saved = try #require(try await mail.mailRules().first { $0.id == id })
        #expect(saved.isEnabled)
        #expect(SimpleRule(saved) == form)

        try await mail.setMailRule(id, enabled: false)
        #expect(try await mail.mailRules().first { $0.id == id }?.isEnabled == false)

        // An edit made from the rule as it was before the switch keeps the
        // switch as it is now.
        form.match = .is
        form.markRead = false
        form.flag = true
        try await mail.saveMailRule(form.rule(existing: saved, position: 0), isNew: false)
        let edited = try #require(try await mail.mailRules().first { $0.id == id })
        #expect(SimpleRule(edited) == form)
        #expect(edited.isEnabled == false)

        try await mail.destroyMailRule(id)
        #expect(try await mail.mailRules().contains { $0.id == id } == false)
    }

    @Test func makesSwitchesAndDeletesMaskedAddresses() async throws {
        let mail = try await LiveServer.userMail()
        let expiry = Date().addingTimeInterval(3600)
        let temporary = try await mail.createMaskedEmail(description: "Keel 测试", expiresAt: expiry)
        let lasting = try await mail.createMaskedEmail(description: "", expiresAt: nil)
        #expect(temporary.email.contains("@"))
        #expect(lasting.email.contains("@"))
        #expect(temporary.email != lasting.email)

        var listed = try await mail.maskedEmails()
        let found = try #require(listed.first { $0.id == temporary.id })
        #expect(found.description == "Keel 测试")
        #expect(found.isTemporary)
        #expect(abs(found.expiresAt!.timeIntervalSince(expiry)) < 2)
        #expect(listed.first { $0.id == lasting.id }?.isTemporary == false)

        try await mail.setMaskedEmail(lasting.id, enabled: false)
        listed = try await mail.maskedEmails()
        #expect(listed.first { $0.id == lasting.id }?.enable == false)

        try await mail.destroyMaskedEmail(temporary.id)
        try await mail.destroyMaskedEmail(lasting.id)
        listed = try await mail.maskedEmails()
        #expect(!listed.contains { $0.id == temporary.id || $0.id == lasting.id })
    }

    @Test func temporaryAddressGetsItsCode() async throws {
        let mail = try await LiveServer.userMail()
        let start = Date().addingTimeInterval(-60)
        let prefix = TempMail.randomPrefix()
        let address = try await mail.createMaskedEmail(
            description: TempMail.marker, expiresAt: Date().addingTimeInterval(900), prefix: prefix)
        defer { Task { try? await mail.destroyMaskedEmail(address.id) } }
        #expect(address.email.hasPrefix(prefix + "."))

        let id = try await LiveServer.importMessage(mail, subject: "你的验证码是 482913", to: address.email)
        let received = try await mail.emails(receivedSince: start)
        let email = try #require(received.first { $0.id == id })
        #expect(TempMail.isAddressed(email, to: address.email.uppercased()))
        #expect(VerificationCode.find(in: email) == "482913")
        #expect(!received.contains { $0.id != id && TempMail.isAddressed($0, to: address.email) })

        // Expired ones go in one request; others, and lasting ones, stay.
        let gone = try await mail.createMaskedEmail(
            description: TempMail.marker, expiresAt: Date().addingTimeInterval(2))
        try await Task.sleep(for: .seconds(3))
        let cleared = try await mail.clearExpiredTemporaryAddresses()
        #expect(cleared.contains(gone.id) && !cleared.contains(address.id))
        #expect(try await mail.maskedEmails().contains { $0.id == gone.id } == false)
    }

    @Test func appPasswordsWorkUntilRevoked() async throws {
        let mail = try await LiveServer.userMail()
        let created = try await mail.createAppPassword(named: "Keel 测试")
        #expect(try await mail.appPasswords().contains { $0.id == created.id && $0.description == "Keel 测试" })
        _ = try await LiveServer.userClient(password: created.secret).fetchSession()

        try await mail.revokeAppPassword(created.id)
        #expect(try await mail.appPasswords().contains { $0.id == created.id } == false)
        // One failed attempt; Stalwart bans an address only after several.
        await #expect(throws: JMAPError.unauthorized) {
            _ = try await LiveServer.userClient(password: created.secret).fetchSession()
        }
    }
}
