import Foundation
import Testing

@testable import JMAP
@testable import KeelAdmin

@Suite("Domain DNS records")
struct DNSZoneTests {
    /// As v1.2.4 writes it, plus a DKIM key split in two strings, a TTL and
    /// a record continued in parentheses.
    static let zone = """
        example.org. IN TXT "v=spf1 mx -all"
        example.org. IN MX 10 mail.example.org.
        _dmarc.example.org. IN TXT "v=DMARC1; p=reject; rua=mailto:postmaster@example.org"
        _imaps._tcp.example.org. IN SRV 0 1 993 mail.example.org.
        mta-sts.example.org. IN CNAME mail.example.org.
        _mta-sts.example.org. IN TXT "v=STSv1; id=138449342089700316"
        _smtp._tls.example.org. IN TXT "v=TLSRPTv1; rua=mailto:postmaster@example.org"
        autoconfig.example.org. IN CNAME mail.example.org.
        202612r._domainkey.example.org. 3600 IN TXT "v=DKIM1; k=rsa; p=MIIBIjAN" "BgkqhkiG9w0B"
        ; a comment
        www.example.org. IN A ( 192.0.2.1 ) ; trailing
        """

    @Test func readsEachRecord() {
        let records = DNSZone.parse(Self.zone)
        #expect(records.count == 10)
        #expect(records[0].name == "example.org")
        #expect(records[0].type == "TXT")
        #expect(records[0].value == "v=spf1 mx -all")
        #expect(records[1].value == "10 mail.example.org.")
        #expect(records[8].value == "v=DKIM1; k=rsa; p=MIIBIjANBgkqhkiG9w0B")
        #expect(records[8].type == "TXT")
        #expect(records[9].type == "A")
        #expect(records[9].value == "192.0.2.1")
    }

    @Test func namesHostsRelativeToTheDomain() {
        let records = DNSZone.parse(Self.zone)
        #expect(records[0].host(in: "example.org") == "@")
        #expect(records[2].host(in: "Example.org") == "_dmarc")
        #expect(records[3].host(in: "example.org") == "_imaps._tcp")
        #expect(records[3].host(in: "other.org") == "_imaps._tcp.example.org")
    }

    @Test func groupsByPurpose() {
        let purposes = DNSZone.parse(Self.zone).map(\.purpose)
        #expect(
            purposes == [
                .authentication, .receiving, .authentication, .clients, .security, .security, .security, .clients,
                .authentication, .other,
            ])
    }
}

@Suite("Delivery test")
struct DeliveryTestTests {
    /// v1.2.4 testing postmaster@gmail.com: IPv4 port 25 times out, IPv6
    /// goes through to RCPT TO.
    @Test func foldsTheStagesIntoSteps() throws {
        let events = EventSourceParser.parse(try Fixture.text("live_delivery.txt"))
        let stages = events.flatMap(DeliveryStage.decode)
        #expect(stages.first?.type == "mxLookupStart")
        #expect(stages.last?.type == "completed")
        let report = DeliveryReport(stages)
        #expect(report.finished)
        #expect(report.groups.count == 2)
        let lookups = report.groups[0]
        #expect(lookups.hostname == nil)
        #expect(lookups.steps.map(\.kind) == ["mxLookup", "mtaStsFetch", "tlsRptLookup"])
        #expect(lookups.steps.allSatisfy { $0.state == .succeeded })
        #expect(lookups.steps[0].detail?.hasPrefix("5 gmail-smtp-in.l.google.com") == true)
        #expect(lookups.steps[1].detail == "enforce")
        let host = report.groups[1]
        #expect(host.hostname == "gmail-smtp-in.l.google.com")
        let connections = host.steps.filter { $0.kind == "connection" }
        #expect(connections.map(\.state) == [.failed, .succeeded])
        #expect(connections[0].detail == "142.251.169.26\nConnection timeout")
        #expect(host.steps.first { $0.kind == "tlsaLookup" }?.state == .absent)
        #expect(host.steps.contains { $0.kind == "rcptTo" && $0.state == .succeeded })
        #expect(report.deliveredTo(address: true) == "gmail-smtp-in.l.google.com")
        #expect(report.deliveredTo(address: false) == "gmail-smtp-in.l.google.com")
        #expect(report.failure(address: true) == nil)
    }

    @Test func reportsAFailedLookup() {
        let report = DeliveryReport([
            DeliveryStage(type: "mxLookupStart"),
            DeliveryStage(type: "mxLookupError", elapsed: 0, reason: "DNS record not found"),
            DeliveryStage(type: "completed"),
        ])
        #expect(report.deliveredTo(address: false) == nil)
        #expect(report.failure(address: false)?.kind == "mxLookup")
        #expect(report.failure(address: false)?.detail == "DNS record not found")
    }

    @Test func aRefusedRecipientIsNotDelivered() {
        let report = DeliveryReport([
            DeliveryStage(type: "deliveryAttemptStart", hostname: "mx.example.org"),
            DeliveryStage(type: "connectionStart"),
            DeliveryStage(type: "connectionError", elapsed: 30000, reason: "Connection timeout"),
            DeliveryStage(type: "connectionStart"),
            DeliveryStage(type: "connectionSuccess", elapsed: 9),
            DeliveryStage(type: "ehloStart"),
            DeliveryStage(type: "ehloSuccess", elapsed: 9),
            DeliveryStage(type: "rcptToStart"),
            DeliveryStage(type: "rcptToError", elapsed: 9, reason: "550 No such user"),
            DeliveryStage(type: "quitStart"),
            DeliveryStage(type: "quitCompleted", elapsed: 9),
            DeliveryStage(type: "completed"),
        ])
        #expect(report.deliveredTo(address: true) == nil)
        #expect(report.failure(address: true)?.detail == "550 No such user")
    }

    @Test func needsTheEHLOAfterSTARTTLS() {
        let report = DeliveryReport([
            DeliveryStage(type: "deliveryAttemptStart", hostname: "mx.example.org"),
            DeliveryStage(type: "ehloStart"),
            DeliveryStage(type: "ehloSuccess", elapsed: 9),
            DeliveryStage(type: "startTlsStart"),
            DeliveryStage(type: "startTlsSuccess", elapsed: 9),
            DeliveryStage(type: "ehloStart"),
            DeliveryStage(type: "ehloError", elapsed: 9, reason: "Connection reset"),
            DeliveryStage(type: "completed"),
        ])
        #expect(report.deliveredTo(address: false) == nil)
        #expect(report.failure(address: false)?.detail == "Connection reset")
    }

    @Test func settlesALookupThatFoundNothing() {
        let report = DeliveryReport([
            DeliveryStage(type: "mtaStsFetchStart"),
            DeliveryStage(type: "mtaStsNotFound", elapsed: 3),
            DeliveryStage(type: "tlsRptLookupStart"),
            DeliveryStage(type: "tlsRptNotFound", elapsed: 3),
        ])
        #expect(report.groups[0].steps.map(\.kind) == ["mtaStsFetch", "tlsRptLookup"])
        #expect(report.groups[0].steps.allSatisfy { $0.state == .absent })
    }

    @Test func stopsWhatWasGoing() {
        var report = DeliveryReport([DeliveryStage(type: "mxLookupStart")])
        #expect(report.current?.kind == "mxLookup")
        report.halt()
        #expect(report.groups[0].steps[0].state == .stopped)
    }

    @Test func endsWhatNeverAnswered() {
        let report = DeliveryReport([
            DeliveryStage(type: "deliveryAttemptStart"),
            DeliveryStage(type: "connectionStart"),
            DeliveryStage(type: "completed"),
        ])
        #expect(report.groups.last?.steps.first?.state == .failed)
    }

    @Test func showsOnlyWithItsPermission() {
        let native: Set<String> = [AdminAccess.deliveryTest]
        let allowed = AdminAccess(schema: AdminSchema(), account: AdminAccountInfo(permissions: ["liveDeliveryTest"]))
        let denied = AdminAccess(schema: AdminSchema(), account: AdminAccountInfo(permissions: ["sysDomainGet"]))
        #expect(allowed.isVisible(AdminAccess.deliveryTest, native: native))
        #expect(!denied.isVisible(AdminAccess.deliveryTest, native: native))
        #expect(!allowed.isVisible(AdminAccess.deliveryTest))
    }

    @Test func takesADomainOrAnAddress() {
        #expect(DeliveryReport.isTarget("gmail.com"))
        #expect(DeliveryReport.isTarget("someone@example.org "))
        #expect(!DeliveryReport.isTarget("gmail"))
        #expect(!DeliveryReport.isTarget("@gmail.com"))
        #expect(!DeliveryReport.isTarget("a b.com"))
        #expect(!DeliveryReport.isTarget("a@b@c.com"))
        #expect(!DeliveryReport.isTarget("x.c"))
    }

    @Test func streamsFromTheLivePath() async throws {
        let text = try Fixture.data("live_delivery.txt")
        let transport = MockTransport { _ in (200, text) }
        let client = JMAPClient(
            sessionURL: URL(string: "https://mail.example.org/jmap/session")!,
            authenticator: BasicAuthenticator(username: "admin", password: "x"), transport: transport)
        let service = AdminService(client: client, accountId: "a")
        var types: [String] = []
        for try await stage in try await service.deliveryTest(to: "postmaster@gmail.com") { types.append(stage.type) }
        #expect(types.last == "completed")
        #expect(types.count == 31)
        #expect(
            transport.requests.last?.url?.absoluteString
                == "https://mail.example.org/api/live/delivery/postmaster@gmail.com?timeout=30")
    }

    @Test func saysWhyTheServerRefused() async throws {
        let problem = #"{"type":"about:blank","status":400,"title":"Invalid parameters","detail":"Invalid delivery target"}"#
        let transport = MockTransport { _ in (400, Data(problem.utf8)) }
        let client = JMAPClient(
            sessionURL: URL(string: "https://mail.example.org/jmap/session")!,
            authenticator: BasicAuthenticator(username: "admin", password: "x"), transport: transport)
        let service = AdminService(client: client, accountId: "a")
        await #expect(throws: JMAPError.self) { _ = try await service.deliveryTest(to: "bad") }
        do {
            _ = try await service.deliveryTest(to: "bad")
        } catch JMAPError.http(let status, let details) {
            #expect(status == 400)
            #expect(details?.detail == "Invalid delivery target")
        }
    }
}

@Suite("List filters")
struct ListFilterTests {
    @Test func writesConditionsAsTheWebAdminDoes() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(FilterChoice.equals("Failed").conditions("status") == ["status": "Failed"])
        #expect(
            FilterChoice.between(after: now, before: nil).conditions("expiresAt")
                == ["expiresAtIsGreaterThanOrEqual": "2027-01-15T08:00:00Z"])
        #expect(
            FilterChoice.between(after: nil, before: now).conditions("due") == ["dueIsLessThan": "2027-01-15T08:00:00Z"])
        #expect(FilterChoice.moreThanZero.conditions("totalFailedSessions") == ["totalFailedSessionsIsGreaterThan": 0])
        #expect(FilterChoice.zero.conditions("totalFailedSessions") == ["totalFailedSessions": 0])
    }

    @Test func offersDatesThatFitTheField() {
        #expect(FilterChoice.datePresets(for: "expiresAt").first?.label == "已到期")
        #expect(FilterChoice.datePresets(for: "timestamp").first?.label == "过去 1 小时")
    }
}
