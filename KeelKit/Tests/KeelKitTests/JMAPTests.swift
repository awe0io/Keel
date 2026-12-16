import Foundation
import Testing

@testable import JMAP

@Suite("Session")
struct SessionTests {
    @Test func decodesStalwartSession() throws {
        let session = try JMAPCoding.decoder.decode(Session.self, from: Fixture.data("session.json"))
        #expect(session.mailAccountId == "d333333")
        #expect(session.isAuthenticated)
        #expect(session.isStalwart)
        #expect(session.serverImplementation?.hasPrefix("Stalwart") == true)
        #expect(session.core.maxCallsInRequest == 16)
        #expect(session.core.maxObjectsInGet == 500)
        #expect(session.supports(Capability.submission))
        #expect(session.account("d333333", supports: Capability.stalwart))
    }

    @Test func anonymousSessionIsNotSignedIn() throws {
        let session = try JMAPCoding.decoder.decode(Session.self, from: Fixture.data("session_anonymous.json"))
        #expect(!session.isAuthenticated)
        #expect(session.isStalwart)
        #expect(session.mailAccountId == nil)
    }

    @Test func resolvesRelativeURLs() throws {
        let session = try JMAPCoding.decoder.decode(Session.self, from: Fixture.data("session.json"))
        let endpoints = SessionEndpoints(session: session, sessionURL: fixtureSessionURL)
        #expect(endpoints.apiURL?.absoluteString == "http://127.0.0.1:18890/jmap/")
        #expect(endpoints.uploadURL(accountId: "d333333")?.absoluteString == "http://127.0.0.1:18890/jmap/upload/d333333/")
        let download = endpoints.downloadURL(
            accountId: "d333333", blobId: "abc", name: "季度 报告/v2.pdf", type: "application/pdf")
        #expect(download?.path.hasPrefix("/jmap/download/d333333/abc/") == true)
        #expect(download?.absoluteString.contains("%2F") == true)
        #expect(download?.absoluteString.contains("accept=application%2Fpdf") == true)
        // A name that is only dots would be read as a path step, losing the blob.
        for name in ["..", ".", ""] {
            let odd = endpoints.downloadURL(accountId: "d333333", blobId: "abc", name: name, type: "text/plain")
            #expect(odd?.path.hasPrefix("/jmap/download/d333333/abc/attachment") == true, "\(name)")
        }
        let events = endpoints.eventSourceURL(ping: 60)?.absoluteString
        #expect(events == "http://127.0.0.1:18890/jmap/eventsource/?types=*&closeafter=no&ping=60")
    }
}

@Suite("Requests and responses")
struct ResponseTests {
    @Test func buildsRequestWithReferences() throws {
        var builder = RequestBuilder(using: [Capability.mail, Capability.core, Capability.mail])
        let query = builder.call("Email/query", ["accountId": "a"], as: QueryResponse.self)
        builder.call("Email/get", ["accountId": "a", "#ids": query.reference("/ids")])
        let json = try JMAPCoding.decoder.decode(JSONValue.self, from: builder.body())
        #expect(json["using"] == .strings([Capability.core, Capability.mail]))
        let calls = try #require(json["methodCalls"]?.arrayValue)
        #expect(calls.count == 2)
        #expect(calls[0] == ["Email/query", ["accountId": "a"], "c0"])
        #expect(calls[1].arrayValue?[1]["#ids"] == ["resultOf": "c0", "name": "Email/query", "path": "/ids"])
    }

    @Test func decodesMailboxListing() throws {
        let response = try Fixture.response("email_query_list.json")
        let query = try response.get(MethodCall<QueryResponse>(name: "Email/query", id: "q"))
        #expect(query.ids.count == 3)
        #expect(query.total == 3)
        let emails = try response.get(MethodCall<GetResponse<Email>>(name: "Email/get", id: "g")).list
        #expect(emails.count == 3)
        let invoice = try #require(emails.first)
        #expect(invoice.subject == "Invoice for December")
        #expect(invoice.from?.first == EmailAddress(name: "Billing", email: "billing@example.net"))
        #expect(invoice.to?.first?.name == nil)
        #expect(invoice.isFlagged)
        #expect(!invoice.isSeen)
        #expect(invoice.hasAttachment)
        #expect(invoice.receivedAt == JMAPCoding.parseDate("2026-12-10T07:30:00Z"))
        let reply = emails[2]
        #expect(reply.subject == "Re: 周五的发布计划")
        #expect(reply.cc?.first?.displayName == "Keel Tester")
        let threads = try response.get(MethodCall<GetResponse<EmailThread>>(name: "Thread/get", id: "t")).list
        #expect(threads.first(where: { $0.id == reply.threadId })?.emailIds.count == 2)
    }

    @Test func decodesBodies() throws {
        let response = try Fixture.response("email_get_body.json")
        let emails = try response.get(MethodCall<GetResponse<Email>>(name: "Email/get", id: "b")).list
        #expect(emails.count == 3)
        let newsletter = try #require(emails.first { $0.subject == "Stalwart 1.2 is out" })
        #expect(newsletter.htmlBody?.first?.type == "text/html")
        #expect(newsletter.attachments?.first?.cid == "logo@example.com")
        #expect(newsletter.attachments?.first?.isInline == true)
        let plan = try #require(emails.first { $0.subject == "周五的发布计划" })
        // Plain text mail: htmlBody holds the text/plain part.
        #expect(plan.htmlBody?.first?.type == "text/plain")
        #expect(plan.messageId == ["plan-1@example.org"])
        let partId = try #require(plan.textBody?.first?.partId)
        #expect(plan.bodyValues?[partId]?.value.contains("回归测试") == true)
    }

    @Test func decodesSetResults() throws {
        let response = try Fixture.response("email_set_update.json")
        let set = try response.get(MethodCall<SetResponse>(name: "Email/set", id: "s"))
        #expect(set.updated?.keys.sorted() == ["eaaaaac", "maaaaad"])
        #expect(set.notUpdated?["zzzzzz"]?.type == "notFound")
        #expect(set.newState == "saq")

        let send = try Fixture.response("email_send.json")
        let created = try send.get(MethodCall<SetResponse>(name: "Email/set", id: "d"))
        #expect(created.createdId("draft") == "eaaaaag")

        let identity = try Fixture.response("identity_set.json")
        let failed = try identity.get(MethodCall<SetResponse>(name: "Identity/set", id: "i"))
        #expect(failed.notCreated?["me"]?.type == "invalidProperties")
        #expect(failed.firstError?.properties == ["email"])
    }

    @Test func decodesChanges() throws {
        let emails = try Fixture.response("email_changes.json")
            .get(MethodCall<ChangesResponse>(name: "Email/changes", id: "c"))
        #expect(emails.updated == ["eaaaaac", "maaaaad"])
        #expect(!emails.hasMoreChanges)
        let mailboxes = try Fixture.response("mailbox_changes.json")
            .get(MethodCall<ChangesResponse>(name: "Mailbox/changes", id: "c"))
        #expect(mailboxes.created == ["h"])
        #expect(mailboxes.updatedProperties?.contains("unreadEmails") == true)
    }

    @Test func surfacesMethodErrors() throws {
        let response = try Fixture.response("error_unknown_method.json")
        #expect(throws: JMAPError.method(MethodError(type: "unknownMethod", description: "Nope/get"))) {
            try response.get(MethodCall<JSONValue>(name: "Nope/get", id: "x"))
        }
        #expect(throws: JMAPError.missingResponse("Email/get")) {
            try response.get(MethodCall<JSONValue>(name: "Email/get", id: "y"))
        }
    }

    @Test func decodesOtherObjects() throws {
        let mailboxes = try Fixture.response("mailbox_get.json")
            .get(MethodCall<GetResponse<Mailbox>>(name: "Mailbox/get", id: "m")).list
        #expect(Set(mailboxes.compactMap(\.role)) == ["inbox", "drafts", "sent", "junk", "trash"])
        #expect(mailboxes.allSatisfy { $0.myRights?.mayAddItems == true })

        let snippets = try Fixture.response("email_search.json")
            .get(MethodCall<GetResponse<SearchSnippet>>(name: "SearchSnippet/get", id: "s"))
        #expect(snippets.notFound.isEmpty)

        let quota = try Fixture.response("quota_get.json")
            .get(MethodCall<GetResponse<Quota>>(name: "Quota/get", id: "q"))
        #expect(quota.list.isEmpty)

        let vacation = try Fixture.response("vacation_get.json")
            .get(MethodCall<GetResponse<VacationResponse>>(name: "VacationResponse/get", id: "v"))
        #expect(vacation.list.first?.isEnabled == false)

        let upload = try JMAPCoding.decoder.decode(UploadResponse.self, from: Fixture.data("upload.json"))
        #expect(upload.type == "message/rfc822")

        let problem = try JMAPCoding.decoder.decode(ProblemDetails.self, from: Fixture.data("problem_unauthorized.json"))
        #expect(problem.status == 401)
    }
}

@Suite("EventSource")
struct EventSourceTests {
    @Test func parsesCapturedStream() throws {
        let events = EventSourceParser.parse(try Fixture.text("eventsource.txt"))
        let state = try #require(events.first { $0.event == "state" })
        let change = try JMAPCoding.decoder.decode(StateChange.self, from: Data(state.data.utf8))
        #expect(change.changed["d333333"]?["Email"] != nil)
    }

    @Test func followsTheSpec() {
        let text = ": comment\r\nevent: state\r\ndata: {\"a\":\r\ndata: 1}\r\nid: 7\r\n\r\ndata:no space\n\nevent: ping\ndata: x"
        let events = EventSourceParser.parse(text)
        #expect(events.count == 2)
        #expect(events[0] == ServerSentEvent(event: "state", data: "{\"a\":\n1}", id: "7"))
        #expect(events[1].event == "message")
        #expect(events[1].data == "no space")
    }

    @Test func splitsLinesKeepingEmptyOnes() {
        var splitter = EventSourceLineSplitter()
        let lines = splitter.feed(Array("a\r\n\r\nb\rc\n".utf8)) + splitter.finish()
        #expect(lines == ["a", "", "b", "c"])
    }

    /// A byte order mark at the start is not part of the first field, and
    /// a line that never ends stops growing (#73).
    @Test func dropsTheByteOrderMarkAndCapsLongLines() {
        var splitter = EventSourceLineSplitter()
        let lines = splitter.feed([0xEF, 0xBB, 0xBF] + Array("event: state\n".utf8)) + splitter.finish()
        #expect(lines == ["event: state"])
        // Only at the very start.
        var plain = EventSourceLineSplitter()
        #expect(plain.feed(Array("a\n".utf8)) + plain.feed([0xEF, 0xBB, 0xBF, 0x0A]) == ["a", "\u{FEFF}"])
        // The first bytes only looked like one.
        var almost = EventSourceLineSplitter()
        #expect(almost.feed([0xEF, 0x41, 0x0A]).first?.hasSuffix("A") == true)
        var long = EventSourceLineSplitter()
        let line = long.feed(Array(repeating: 0x61, count: EventSourceLineSplitter.maxLine + 10) + [0x0A])
        #expect(line.first?.utf8.count == EventSourceLineSplitter.maxLine)
    }
}

@Suite("JSON")
struct JSONValueTests {
    @Test func keepsIntegersAndBooleansApart() throws {
        let value = try JMAPCoding.decoder.decode(JSONValue.self, from: Data(#"{"a":1,"b":true,"c":1.5,"d":null}"#.utf8))
        #expect(value["a"] == .int(1))
        #expect(value["b"] == .bool(true))
        #expect(value["c"] == .double(1.5))
        #expect(value["d"] == .null)
    }

    @Test func parsesDatesWithAndWithoutFractions() {
        #expect(JMAPCoding.parseDate("2026-12-10T07:30:00Z") != nil)
        #expect(JMAPCoding.parseDate("2026-12-10T07:30:00.123Z") != nil)
        #expect(JMAPCoding.parseDate("2026-12-10T15:30:00+08:00") == JMAPCoding.parseDate("2026-12-10T07:30:00Z"))
    }
}

@Suite("Cancellation")
struct CancellationTests {
    func client(failingWith error: URLError) -> JMAPClient {
        JMAPClient(
            sessionURL: fixtureSessionURL, authenticator: BasicAuthenticator(username: "u", password: "p"),
            transport: MockTransport { _ -> (Int, Data) in throw error })
    }

    @Test func droppedRequestIsNotAConnectionProblem() async {
        do {
            _ = try await client(failingWith: URLError(.cancelled)).fetchSession()
            Issue.record("expected an error")
        } catch {
            #expect(error as? JMAPError == .cancelled)
            #expect(error.isCancellation)
        }
        #expect(CancellationError().isCancellation)
    }

    @Test func realFailuresStillCount() async {
        do {
            _ = try await client(failingWith: URLError(.timedOut)).fetchSession()
            Issue.record("expected an error")
        } catch {
            #expect(error as? JMAPError == .transport("服务器没有响应"))
            #expect(!error.isCancellation)
        }
    }
}

@Suite("Dropped connections")
struct DroppedConnectionTests {
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int { lock.withLock { value += 1; return value } }
    }

    /// Fails the first `failures` JMAP requests the way a connection iOS
    /// kept while in the background does.
    func client(failures: Int) -> (JMAPClient, MockTransport) {
        let count = Counter()
        let transport = MockTransport { request in
            guard request.httpMethod == "POST" else { return (200, try Fixture.data("session.json")) }
            if count.next() <= failures { throw URLError(.networkConnectionLost) }
            let answer: JSONValue = ["methodResponses": .array([]), "sessionState": .string("s")]
            return (200, try JMAPCoding.encoder.encode(answer))
        }
        let client = JMAPClient(
            sessionURL: fixtureSessionURL, authenticator: BasicAuthenticator(username: "u", password: "p"),
            transport: transport)
        return (client, transport)
    }

    func posts(_ transport: MockTransport) -> Int {
        transport.requests.filter { $0.httpMethod == "POST" }.count
    }

    @Test func readsAreTriedAgain() async throws {
        let (client, transport) = client(failures: 2)
        var builder = RequestBuilder()
        _ = builder.call("Email/query", ["accountId": .string("a")], as: QueryResponse.self)
        _ = builder.call("Email/get", ["accountId": .string("a")], as: QueryResponse.self)
        #expect(builder.isReadOnly)
        _ = try await client.send(builder)
        #expect(posts(transport) == 3)
    }

    @Test func readsGiveUpAfterTwoMoreTries() async {
        let (client, transport) = client(failures: 5)
        var builder = RequestBuilder()
        _ = builder.call("Mailbox/get", ["accountId": .string("a")], as: QueryResponse.self)
        await #expect(throws: JMAPError.transport("没有网络连接")) { try await client.send(builder) }
        #expect(posts(transport) == 3)
    }

    @Test func changesAreNotSentTwice() async {
        let (client, transport) = client(failures: 1)
        var builder = RequestBuilder()
        _ = builder.call("Email/get", ["accountId": .string("a")], as: QueryResponse.self)
        _ = builder.call("Email/set", ["accountId": .string("a")], as: SetResponse.self)
        #expect(!builder.isReadOnly)
        await #expect(throws: JMAPError.transport("没有网络连接")) { try await client.send(builder) }
        #expect(posts(transport) == 1)
    }
}

@Suite("Masked addresses")
struct MaskedEmailTests {
    /// `masked_emails.json`: what Stalwart 1.2.4 returns from
    /// `x:MaskedEmail/get` for a lasting address, a disabled temporary one
    /// and one made with nothing set (captured by `scripts/capture-fixtures.py`).
    @Test func decodesWhatTheServerReturns() throws {
        let arguments = try Fixture.arguments("masked_emails.json", "x:MaskedEmail/get")
        let list = try arguments.decode(GetResponse<MaskedEmail>.self).list
        let byPurpose = Dictionary(uniqueKeysWithValues: list.map { ($0.description ?? "", $0) })

        let lasting = try #require(byPurpose["论坛注册"])
        #expect(lasting.enable && !lasting.isTemporary && lasting.email.hasSuffix("@keel.test"))
        #expect(lasting.createdAt != nil)

        let temporary = try #require(byPurpose["收验证码"])
        #expect(!temporary.enable && temporary.isTemporary)
        let made = try #require(temporary.createdAt), expires = try #require(temporary.expiresAt)
        #expect(expires.timeIntervalSince(made) == 86_400)
        #expect(!temporary.isExpired(at: made) && temporary.isExpired(at: expires))

        let bare = try #require(byPurpose[""])
        #expect(bare.description == nil && bare.enable && bare.expiresAt == nil && bare.forDomain == nil)
    }

    @Test func sortsTemporaryThenLastingThenExpired() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let addresses = [
            MaskedEmail(id: "old", email: "a@x", createdAt: now.addingTimeInterval(-500)),
            MaskedEmail(id: "gone", email: "b@x", expiresAt: now.addingTimeInterval(-10)),
            MaskedEmail(id: "later", email: "c@x", expiresAt: now.addingTimeInterval(7200)),
            MaskedEmail(id: "new", email: "d@x", createdAt: now.addingTimeInterval(-5)),
            MaskedEmail(id: "soon", email: "e@x", expiresAt: now.addingTimeInterval(60)),
        ]
        #expect(MaskedEmail.sorted(addresses, now: now).map(\.id) == ["soon", "later", "new", "old", "gone"])
    }
}

@Suite("Credentials")
struct CredentialTests {
    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func raise() { lock.withLock { count += 1 } }
        var raised: Int { lock.withLock { count } }
    }

    func query() -> RequestBuilder {
        var builder = RequestBuilder()
        _ = builder.call("Email/query", ["accountId": .string("a")], as: QueryResponse.self)
        return builder
    }

    @Test func aRejectionStopsEveryLaterRequest() async throws {
        let transport = MockTransport { request in
            guard request.httpMethod == "POST" else { return (200, try Fixture.data("session.json")) }
            return (401, Data())
        }
        let client = JMAPClient(
            sessionURL: fixtureSessionURL, authenticator: BasicAuthenticator(username: "u", password: "p"),
            transport: transport)
        let flag = Flag()
        await client.whenRejected { flag.raise() }
        for _ in 0..<3 {
            await #expect(throws: JMAPError.unauthorized) { _ = try await client.send(query()) }
        }
        await #expect(throws: JMAPError.unauthorized) {
            _ = try await client.download(accountId: "a", blobId: "b", name: "n", type: "t")
        }
        #expect(transport.requests.filter { $0.httpMethod == "POST" }.count == 1)
        #expect(flag.raised == 1)
        #expect(await client.isRejected)
    }

    @Test func aManagementRejectionDoesNotEndTheSession() async throws {
        let transport = MockTransport { request in
            if request.url?.path == "/api/account" { return (401, Data()) }
            return (200, try Fixture.data("session.json"))
        }
        let client = JMAPClient(
            sessionURL: fixtureSessionURL, authenticator: BasicAuthenticator(username: "u", password: "p"),
            transport: transport)
        await #expect(throws: JMAPError.unauthorized) { _ = try await client.fetch(path: "/api/account") }
        #expect(await !client.isRejected)
        _ = try await client.fetchSession()
    }

    /// An HTTPS account never sends its credentials over plain HTTP, even
    /// to an endpoint its session names.
    @Test func credentialsNeverDropToPlainHTTP() async throws {
        let body = Data(
            try Fixture.text("session.json").replacingOccurrences(
                of: "\"/jmap/download/", with: "\"http://mail.example.org/jmap/download/"
            ).utf8)
        let transport = MockTransport { _ in (200, body) }
        let client = JMAPClient(
            sessionURL: URL(string: "https://mail.example.org/jmap/session")!,
            authenticator: BasicAuthenticator(username: "u", password: "p"), transport: transport)
        await #expect(throws: JMAPError.self) {
            _ = try await client.download(accountId: "a", blobId: "b", name: "n", type: "t")
        }
        #expect(transport.requests.allSatisfy { $0.url?.scheme == "https" })
    }

    /// A server whose session names its endpoints on another host (its
    /// configured URL differs from the one signed in to) still works:
    /// the session is the server's own word.
    @Test func endpointsTheSessionNamesAreTrusted() async throws {
        let body = Data(
            try Fixture.text("session.json")
                .replacingOccurrences(of: "\"/jmap/", with: "\"https://mail.example.org/jmap/")
                .utf8)
        let transport = MockTransport { request in
            if request.httpMethod == "POST" {
                let answer: JSONValue = ["methodResponses": .array([]), "sessionState": .string("s")]
                return (200, try JMAPCoding.encoder.encode(answer))
            }
            return (200, body)
        }
        let client = JMAPClient(
            sessionURL: fixtureSessionURL, authenticator: BasicAuthenticator(username: "u", password: "p"),
            transport: transport)
        _ = try await client.send(query())
        #expect(transport.requests.last?.url?.host == "mail.example.org")
        #expect(transport.requests.last?.value(forHTTPHeaderField: "Authorization") != nil)
    }

    @Test func aSchemaOnAnotherSiteIsFetchedWithoutCredentials() async throws {
        let transport = MockTransport { _ in (200, Data("{}".utf8)) }
        let client = JMAPClient(
            sessionURL: fixtureSessionURL, authenticator: BasicAuthenticator(username: "u", password: "p"),
            transport: transport)
        _ = try await client.fetch(path: "https://cdn.example/schema/abc")
        #expect(transport.requests.count == 1)
        #expect(transport.requests[0].value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func originsCompareSchemeHostAndPort() {
        let base = URL(string: "https://mail.example.org/jmap/session")!
        #expect(Origin.same(base, URL(string: "https://MAIL.example.org:443/jmap/")!))
        #expect(!Origin.same(base, URL(string: "http://mail.example.org/jmap/")!))
        #expect(!Origin.same(base, URL(string: "https://mail.example.org:8443/jmap/")!))
        #expect(!Origin.same(base, URL(string: "https://example.org/jmap/")!))
    }

    @Test func redirectsKeepCredentialsOnTheirSite() {
        let api = URL(string: "https://mail.example.org/jmap/")!
        // With credentials: followed on the same site, stopped elsewhere.
        #expect(CredentialRedirects.follows(from: api, to: URL(string: "https://mail.example.org/jmap/api/")!, credentialed: true))
        #expect(!CredentialRedirects.follows(from: api, to: URL(string: "https://evil.example/")!, credentialed: true))
        #expect(!CredentialRedirects.follows(from: api, to: URL(string: "http://mail.example.org/jmap/")!, credentialed: true))
        #expect(!CredentialRedirects.follows(from: api, to: nil, credentialed: true))
        // Without: anywhere.
        #expect(CredentialRedirects.follows(from: api, to: URL(string: "https://cdn.example/")!, credentialed: false))
    }
}

@Suite("Client lifecycle")
struct ClientLifecycleTests {
    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func raise() { lock.withLock { count += 1 } }
        var raised: Int { lock.withLock { count } }
    }

    func query() -> RequestBuilder {
        var builder = RequestBuilder()
        _ = builder.call("Email/query", ["accountId": .string("a")], as: QueryResponse.self)
        return builder
    }

    func makeClient(_ transport: MockTransport) -> JMAPClient {
        JMAPClient(
            sessionURL: fixtureSessionURL, authenticator: BasicAuthenticator(username: "u", password: "p"),
            transport: transport)
    }

    func answer(sessionState: String) throws -> Data {
        let json: JSONValue = ["methodResponses": .array([]), "sessionState": .string(sessionState)]
        return try JMAPCoding.encoder.encode(json)
    }

    /// Signed out: nothing more reaches the server, every call fails as
    /// cancelled (not as the credentials failing), and nobody is asked to
    /// sign in again.
    @Test func closingStopsEverything() async throws {
        let transport = MockTransport { request in
            if request.httpMethod == "POST" { return (401, Data()) }
            return (200, try Fixture.data("session.json"))
        }
        let client = makeClient(transport)
        let flag = Flag()
        await client.whenRejected { flag.raise() }
        _ = try await client.fetchSession()
        await client.close()
        let before = transport.requests.count
        await #expect(throws: JMAPError.cancelled) { _ = try await client.send(query()) }
        await #expect(throws: JMAPError.cancelled) { _ = try await client.fetchSession() }
        await #expect(throws: JMAPError.cancelled) { _ = try await client.stateChanges() }
        await #expect(throws: JMAPError.cancelled) {
            _ = try await client.download(accountId: "a", blobId: "b", name: "n", type: "t")
        }
        #expect(transport.requests.count == before)
        #expect(flag.raised == 0)
        #expect(await !client.isRejected)
    }

    /// A new `sessionState` in an answer (accounts or capabilities
    /// changed) has the session fetched again before the next request.
    @Test func aNewSessionStateRefetchesTheSession() async throws {
        let states = ["12a06551", "changed", "changed"]
        let posts = DroppedConnectionTests.Counter()
        let transport = MockTransport { request in
            guard request.httpMethod == "POST" else { return (200, try Fixture.data("session.json")) }
            return (200, try self.answer(sessionState: states[posts.next() - 1]))
        }
        let client = makeClient(transport)
        func sessionFetches() -> Int { transport.requests.filter { $0.httpMethod != "POST" }.count }
        _ = try await client.send(query())
        _ = try await client.send(query())
        #expect(sessionFetches() == 1)
        // The second answer named another state: fetched again, once.
        _ = try await client.send(query())
        #expect(sessionFetches() == 2)
    }

    @Test func pushYieldsStateChanges() async throws {
        let transport = MockTransport { request in
            if request.url?.path.hasPrefix("/jmap/eventsource") == true {
                return (200, try Fixture.data("eventsource.txt"))
            }
            return (200, try Fixture.data("session.json"))
        }
        let client = makeClient(transport)
        var changes: [StateChange] = []
        for try await change in try await client.stateChanges() { changes.append(change) }
        #expect(changes.first == StateChange(changed: ["d333333": ["Email": "sa2"]]))
        let push = try #require(transport.requests.last)
        #expect(push.value(forHTTPHeaderField: "Accept") == "text/event-stream")
        #expect(push.value(forHTTPHeaderField: "Authorization") != nil)
    }

    /// A 401 on the push connection is the credentials failing, as for
    /// any JMAP request: the session ends, once.
    @Test func pushRejectedEndsTheSession() async throws {
        let transport = MockTransport { request in
            if request.url?.path.hasPrefix("/jmap/eventsource") == true { return (401, Data()) }
            return (200, try Fixture.data("session.json"))
        }
        let client = makeClient(transport)
        let flag = Flag()
        await client.whenRejected { flag.raise() }
        await #expect(throws: JMAPError.unauthorized) { _ = try await client.stateChanges() }
        #expect(await client.isRejected)
        #expect(flag.raised == 1)
        // Nothing more is sent with those credentials.
        let before = transport.requests.count
        await #expect(throws: JMAPError.unauthorized) { _ = try await client.stateChanges() }
        #expect(transport.requests.count == before)
    }

    /// A redirect the transport stopped (it would carry the credentials
    /// to another site) fails with that reason, without ending the session.
    @Test func pushRedirectedStops() async throws {
        let transport = MockTransport(headers: { request in
            if request.url?.path.hasPrefix("/jmap/eventsource") == true {
                return (302, Data(), ["Location": "https://evil.example/"])
            }
            return (200, try Fixture.data("session.json"), [:])
        })
        let client = makeClient(transport)
        await #expect(throws: JMAPClient.offSite) { _ = try await client.stateChanges() }
        #expect(await !client.isRejected)
    }
}
