import Foundation
import Testing

import JMAP
import KeelAdmin

/// The generic admin against the throwaway server: the schema, permissions,
/// and creating, changing and deleting through `x:` methods.
@Suite("Live Stalwart: admin", .enabled(if: LiveServer.isAvailable), .serialized)
struct AdminLiveTests {
    private func admin() async throws -> AdminService {
        let client = LiveServer.client()
        let session = try await client.fetchSession()
        return AdminService(client: client, accountId: try #require(session.mailAccountId))
    }

    @Test func fetchesTheSchemaThroughItsRedirect() async throws {
        let service = try await admin()
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let schema = try await AdminSchemaStore(directory: directory).schema(using: service.client)
        #expect(schema.objects["x:Domain"] != nil)
        #expect(schema.layouts.count == 3)
        let cached = try FileManager.default.contentsOfDirectory(atPath: directory.path())
        #expect(cached.count == 1)

        let account = try await service.accountInfo()
        #expect(account.permissions.contains("sysDomainGet"))
        let access = AdminAccess(schema: schema, account: account)
        #expect(access.navigation().map(\.name).contains("Settings"))
    }

    @Test func createsChangesAndDeletesADomain() async throws {
        let service = try await admin()
        let name = "admin-\(UUID().uuidString.prefix(8).lowercased()).test"
        let created = try await service.create("x:Domain", ["name": .string(name)])
        let id = try #require(created["id"]?.stringValue)

        let page = try await service.page("x:Domain", filter: ["name": .string(name)], properties: ["name", "enable"])
        #expect(page.ids == [id])
        #expect(page.items[id]?["name"] == .string(name))

        try await service.update("x:Domain", id: id, ["description": "Keel test", "aliases": ["alias-\(name)": true]])
        let item = try await service.get("x:Domain", id: id)
        #expect(item["description"] == "Keel test")
        #expect(item["aliases"]?.setMembers == ["alias-\(name)"])

        // A pointer into a nested object changes one field of it…
        try await service.update("x:Domain", id: id, ["dkimManagement/selectorTemplate": "keel-{algorithm}"])
        let dkim = try await service.get("x:Domain", id: id)["dkimManagement"]
        #expect(dkim?["selectorTemplate"] == "keel-{algorithm}")
        #expect(dkim?.typeName == "Automatic")
        // …but another variant has to be sent whole.
        try await service.update("x:Domain", id: id, ["dkimManagement": ["@type": "Manual"]])
        #expect(try await service.get("x:Domain", id: id)["dkimManagement"] == ["@type": "Manual"])

        try await service.destroy("x:Domain", ids: [id])
        await #expect(throws: AdminError.notFound) { try await service.get("x:Domain", id: id) }
    }

    @Test func explainsARejectedValue() async throws {
        let service = try await admin()
        do {
            try await service.create("x:Domain", ["name": ""])
            Issue.record("an empty domain name was accepted")
        } catch let error as AdminError {
            guard case .rejected(let reason) = error else { throw error }
            #expect(reason.properties == ["name"])
        }
    }

    @Test func changesASingletonAndPutsItBack() async throws {
        let service = try await admin()
        let before = try await service.get("x:Jmap", id: "singleton")
        let original = try #require(before["maxSubscriptions"])
        try await service.update("x:Jmap", id: "singleton", ["maxSubscriptions": 16])
        #expect(try await service.get("x:Jmap", id: "singleton")["maxSubscriptions"] == 16)
        try await service.update("x:Jmap", id: "singleton", ["maxSubscriptions": original])
    }

    @Test func runsAnAction() async throws {
        let service = try await admin()
        let result = try await service.create("x:Action", ["@type": "ReloadSettings"])
        #expect(result["id"] != nil)
    }

    @Test func readsADomainsDNSRecords() async throws {
        let service = try await admin()
        let name = "dns-\(UUID().uuidString.prefix(8).lowercased()).test"
        let fields: [String: JSONValue] = ["name": .string(name)]
        let created = try await service.create("x:Domain", fields)
        let id = try #require(created["id"]?.stringValue)
        let found = try await service.get("x:Domain", ids: [id], properties: ["dnsZoneFile"])
        let zone = try #require(found.first?["dnsZoneFile"]?.stringValue)
        try await service.destroy("x:Domain", ids: [id])
        let records = DNSZone.parse(zone)
        let mx = records.first { $0.type == "MX" }
        #expect(mx?.host(in: name) == "@")
        #expect(mx?.purpose == DNSRecord.Purpose.receiving)
        let spf = records.first { $0.value.hasPrefix("v=spf1") }
        #expect(spf?.purpose == DNSRecord.Purpose.authentication)
        #expect(records.contains { $0.host(in: name) == "_dmarc" })
    }

    /// A domain that cannot exist: the server says so at the first step,
    /// without needing port 25.
    @Test func runsADeliveryTest() async throws {
        let service = try await admin()
        var report = DeliveryReport()
        for try await stage in try await service.deliveryTest(to: "nobody@keel-missing.invalid", timeout: 5) {
            report.add(stage)
        }
        #expect(report.finished)
        #expect(report.failure(address: true)?.kind == "mxLookup")
        await #expect(throws: JMAPError.self) { _ = try await service.deliveryTest(to: "not a target") }
    }

    @Test func filtersAsTheChipsWrite() async throws {
        let service = try await admin()
        let choices: [(String, String, FilterChoice)] = [
            ("x:DmarcExternalReport", "totalFailedSessions", .moreThanZero),
            ("x:DmarcExternalReport", "totalFailedSessions", .zero),
            ("x:DmarcExternalReport", "expiresAt", .between(after: Date(), before: nil)),
            ("x:QueuedMessage", "due", .between(after: nil, before: Date())),
            ("x:Task", "status", .equals("Failed")),
        ]
        for (object, field, choice) in choices {
            _ = try await service.page(object, filter: choice.conditions(field), limit: 1)
        }
    }
}

@Suite("Live Stalwart: admin as a user", .enabled(if: LiveServer.isAvailable && LiveServer.user != nil), .serialized)
struct AdminUserLiveTests {
    @Test func seesOnlyTheirOwnAccount() async throws {
        let client = try LiveServer.userClient()
        let session = try await client.fetchSession()
        let service = AdminService(client: client, accountId: try #require(session.mailAccountId))
        let schema = try await AdminSchemaStore(
            directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        ).schema(using: client)
        let account = try await service.accountInfo()
        #expect(!account.permissions.contains("sysDomainGet"))
        let access = AdminAccess(schema: schema, account: account)
        #expect(access.navigation().map(\.name) == ["Account"])
        #expect(access.isVisible("x:ApiKey"))
    }

    /// Keel keeps an admin from deleting or demoting the account it signed
    /// in with, found by id: the session's account id is its `x:Account` id.
    @Test func sharesItsIdWithItsAdminAccount() async throws {
        let mine = try #require(try await LiveServer.userClient().fetchSession().mailAccountId)
        let client = LiveServer.client()
        let session = try await client.fetchSession()
        let admin = AdminService(client: client, accountId: try #require(session.mailAccountId))
        let accounts = try await admin.get("x:Account", ids: [mine], properties: ["name"])
        let name = try #require(LiveServer.user?.0.split(separator: "@").first.map(String.init))
        #expect(accounts.first?["name"]?.stringValue == name)
    }

    /// Rights can come through a group's role and the roles it extends:
    /// those are protected too.
    @Test func followsRolesThroughGroupsAndRoles() async throws {
        let client = LiveServer.client()
        let session = try await client.fetchSession()
        let admin = AdminService(client: client, accountId: try #require(session.mailAccountId))
        let lin = try #require(try await LiveServer.userClient().fetchSession().mailAccountId)
        let domain = try #require(
            try await admin.get("x:Account", ids: [lin], properties: ["domainId"]).first?["domainId"]?.stringValue)
        let suffix = UUID().uuidString.prefix(6).lowercased()

        let base = try #require(try await admin.create("x:Role", ["description": "base"])["id"]?.stringValue)
        let ops = try #require(
            try await admin.create("x:Role", ["description": "ops", "roleIds": [base: true]])["id"]?.stringValue)
        let group = try #require(
            try await admin.create("x:Account", [
                "@type": "Group", "name": .string("ops-\(suffix)"), "domainId": .string(domain),
                "roles": ["@type": "Custom", "roleIds": [ops: true]],
            ])["id"]?.stringValue)
        let user = try #require(
            try await admin.create("x:Account", [
                "@type": "User", "name": .string("chief-\(suffix)"), "domainId": .string(domain),
                "memberGroupIds": [group: true],
            ])["id"]?.stringValue)

        let me = try await AdminSelf.load(accountId: user, using: admin)
        #expect(me.domainId == domain)
        #expect(me.groupIds == [group])
        #expect(me.roleIds == [ops, base])
        #expect(me.protection("x:Role", id: base) != nil)

        try await admin.destroy("x:Account", ids: [user, group])
        try await admin.destroy("x:Role", ids: [ops, base])
    }
}
