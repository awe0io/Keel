import Foundation
import Testing

@testable import JMAP
@testable import KeelAdmin

/// The schema v1.2.4 serves, decoded once for all the tests.
private let schema: AdminSchema = {
    // A failure shows up in the first test that touches it.
    (try? AdminSchema.decode(Fixture.data("admin_schema.json"))) ?? AdminSchema()
}()

private func account(_ name: String) throws -> AdminAccountInfo {
    try JSONDecoder().decode(AdminAccountInfo.self, from: Fixture.data(name))
}

@Suite("Admin schema")
struct AdminSchemaTests {
    @Test func decodesEverything() throws {
        let decoded = try AdminSchema.decode(Fixture.data("admin_schema.json"))
        #expect(decoded.objects.count > 150)
        #expect(decoded.layouts.map(\.name) == ["Management", "Settings", "Account"])
        #expect(decoded.objects["x:Domain"]?.kind == .object)
        #expect(decoded.objects["x:SystemSettings"]?.kind == .singleton)
        #expect(decoded.objects["x:Tenant"]?.enterprise == true)
        // Nothing the decoder did not understand.
        let unknownFields = decoded.fields.values.flatMap(\.properties.values).filter {
            if case .unknown = $0.type { return true }
            return false
        }
        #expect(unknownFields.isEmpty)
    }

    @Test func readsFieldTypes() throws {
        let domain = try #require(schema.fields["x:Domain"])
        #expect(domain.properties["name"]?.type == .string(format: .string, nullable: false, maxLength: nil))
        #expect(domain.properties["createdAt"]?.update == .serverSet)
        #expect(
            domain.properties["aliases"]?.type
                == .set(element: .string(format: .string, nullable: false, maxLength: nil), minItems: nil, maxItems: nil))
        #expect(domain.properties["memberTenantId"]?.type == .objectId(name: "x:Tenant", nullable: true))
        let jmap = try #require(schema.fields["x:Jmap"])
        #expect(jmap.properties["uploadTtl"]?.type == .number(format: .duration, nullable: false, min: 1000, max: nil))
    }

    @Test func followsViewsToTheirObjects() throws {
        let users = try #require(schema.resolve("x:Account/User"))
        #expect(users.objectName == "x:Account")
        #expect(users.kind == .object)
        #expect(users.permissionPrefix == "sysAccount")
        #expect(schema.list(for: "x:Account/User")?.filtersStatic == ["@type": "User"])
        #expect(schema.variants(of: "x:Account", fixed: ["@type": "User"]).map(\.name) == ["User"])
        #expect(schema.variants(of: "x:Account").count == 3)
        #expect(schema.resolve("CustomComponent/Dashboard") == nil)
    }

    @Test func picksTheRightForm() throws {
        // A view of a singleton has its own form.
        let network = try #require(schema.form(for: "x:SystemSettings/NetworkSettings", type: nil))
        #expect(network.title == "Network Settings")
        #expect(network.sections.flatMap(\.fields).contains { $0.name == "defaultHostname" })
        // A list view uses its variant's form.
        let user = try #require(schema.form(for: "x:Account/User", type: "User"))
        #expect(user.sections.first?.title == "User Account")
        #expect(user.fields.properties["credentials"] != nil)
        // A nested object with variants.
        let automatic = try #require(schema.form(for: "x:DkimManagement", type: "Automatic"))
        #expect(automatic.fields.properties["selectorTemplate"] != nil)
    }

    @Test func makesNewObjectsFromDefaults() {
        let automatic = schema.newObject("x:DkimManagement", type: "Automatic")
        #expect(automatic.typeName == "Automatic")
        #expect(automatic["rotateAfter"] == 7_776_000_000)
        #expect(schema.newObject("x:DkimManagement", type: "Manual") == ["@type": "Manual"])
        #expect(schema.newObject("x:Rate", type: nil) == ["count": 0, "period": 0])
    }
}

@Suite("Admin permissions")
struct AdminAccessTests {
    @Test func showsAdministratorsEverything() throws {
        let access = AdminAccess(schema: schema, account: try account("admin_account.json"))
        let trees = access.navigation(native: ["VacationResponse"])
        #expect(trees.map(\.name) == ["Management", "Settings", "Account"])
        let management = try #require(trees.first)
        #expect(management.items.map(\.name).contains("Domains"))
        // Community edition: no tenants, no history of deliveries.
        #expect(!access.isVisible("x:Tenant"))
        #expect(!access.isVisible("x:Trace/InboundDelivery"))
        // Actions can only be made.
        let actions = try #require(schema.resolve("x:Action"))
        #expect(access.isCreateOnly(actions))
        #expect(access.isVisible("x:Action"))
        // A singleton is never created or deleted.
        let settings = try #require(schema.resolve("x:SystemSettings"))
        #expect(access.can(.update, settings))
        #expect(!access.can(.destroy, settings))
        // What can cut the phone off from the server stays in the web admin;
        // the ban lists stay so an address can be let back in.
        #expect(!access.isVisible("x:NetworkListener"))
        #expect(!access.isVisible("x:Http/HttpSecurity"))
        #expect(!access.isVisible("x:Certificate"))
        #expect(access.isVisible("x:BlockedIp"))
        // Every view of a web-only object, not just the names listed (a
        // list's "view" link may name another one), and the bare objects.
        #expect(!access.isVisible("x:Jmap"))
        #expect(!access.isVisible("x:SystemSettings"))
        // A queued message's menu links to its delivery history: not on
        // the community edition (#73).
        #expect(!access.isVisible("x:Trace/OutboundDelivery"))
        #expect(access.isVisible("x:Imap"))
        // Their groups go when nothing is left in them.
        let tree = try #require(trees.first { $0.name == "Settings" })
        #expect(!tree.items.map(\.name).contains("Authentication"))
    }

    @Test func hidesTheAutoReplyWithoutItsPermission() throws {
        // The fixture server defines the permission: it decides (#73).
        let user = try account("admin_account_user.json")
        #expect(user.permissions.contains("jmapVacationResponseGet"))
        #expect(AdminAccess(schema: schema, account: user).isVisible("VacationResponse", native: ["VacationResponse"]))
        var denied = user
        denied.permissions.remove("jmapVacationResponseGet")
        let access = AdminAccess(schema: schema, account: denied)
        #expect(!access.isVisible("VacationResponse", native: ["VacationResponse"]))
        // A server that does not define it leaves Keel's own screen open.
        let bare = AdminAccess(schema: AdminSchema(), account: AdminAccountInfo(permissions: []))
        #expect(bare.isVisible("VacationResponse", native: ["VacationResponse"]))
    }

    @Test func leavesOnlyRealObjectsToTheWebAdmin() {
        for name in AdminAccess.webOnly {
            #expect(schema.resolve(name) != nil, "\(name)")
        }
    }

    @Test func showsUsersOnlyTheirAccount() throws {
        let access = AdminAccess(schema: schema, account: try account("admin_account_user.json"))
        let trees = access.navigation(native: ["VacationResponse"])
        #expect(trees.map(\.name) == ["Account"])
        #expect(access.isVisible("x:AppPassword"))
        #expect(!access.isVisible("x:Domain"))
        // Standard JMAP objects only through Keel's own screens.
        #expect(!access.isVisible("Mailbox"))
        #expect(access.isVisible("VacationResponse", native: ["VacationResponse"]))
    }
}

@Suite("Admin values")
struct AdminValueTests {
    @Test func keepsSecretsWithTheirListItems() {
        let credentials: JSONValue = [
            "0": ["@type": "AppPassword", "description": "phone", "secret": "****"],
            "1": ["@type": "AppPassword", "description": "laptop", "secret": "****"],
            "2": ["@type": "ApiKey", "description": "ci", "secret": "****"],
        ]
        var draft = AdminDraft(["credentials": credentials])
        // Removing one leaves the others under their keys: only it goes.
        let removed = credentials.removingListItems(atOffsets: [0])
        #expect(removed.listKeys == ["1", "2"])
        draft.current = ["credentials": removed]
        #expect(draft.patch == ["credentials/0": .null])
        // A new one takes the next key and is sent whole.
        let added = credentials.appendingListItem(["@type": "AppPassword", "description": "tablet"])
        #expect(added.listKeys == ["0", "1", "2", "3"])
        draft.current = ["credentials": added]
        #expect(draft.patch == ["credentials/3": ["@type": "AppPassword", "description": "tablet"]])
        // Keys sort as numbers.
        let long = JSONValue.object(["10": "k", "2": "c", "0": "a"])
        #expect(long.listKeys == ["0", "2", "10"])
        #expect(long.listItems == ["a", "c", "k"])
    }

    @Test func keepsWhatTheServerAddedUnderEditsMadeDuringASave() {
        let one: JSONValue = ["0": ["@type": "AppPassword", "description": "a", "secret": "****"]]
        var draft = AdminDraft(["credentials": one])
        // A new credential goes out…
        let added = one.appendingListItem(["@type": "AppPassword", "description": "b"])
        let sent: JSONValue = ["credentials": added]
        draft.current = sent
        // …and is renamed while it is on its way.
        draft.current = ["credentials": ["0": one["0"]!, "1": ["@type": "AppPassword", "description": "b2"]]]
        // The server gave it a secret and a date.
        let fresh: [String: JSONValue] = [
            "credentials": [
                "0": one["0"]!,
                "1": ["@type": "AppPassword", "description": "b", "secret": "****", "createdAt": "2026-12-10T10:00:00Z"],
            ]
        ]
        draft.rebase(sent: sent, onto: fresh)
        // Only the rename goes; the secret and the date stay.
        #expect(draft.patch == ["credentials/1/description": "b2"])
        // With nothing edited meanwhile, the server's copy is all there is.
        var settled = AdminDraft(["credentials": one])
        settled.current = sent
        settled.rebase(sent: sent, onto: fresh)
        #expect(!settled.isChanged)
        #expect(settled.current == .object(fresh))
    }

    /// Merged by key only while the keys still name the same things: not
    /// once another admin removed an item (the rest moved up) or a variant
    /// changed (#73).
    @Test func carriesNothingAcrossMovedItemsOrVariants() {
        let sent: JSONValue = [
            "0": ["@type": "AppPassword", "description": "a"], "1": ["@type": "AppPassword", "description": "b"],
        ]
        let edited: JSONValue = [
            "0": ["@type": "AppPassword", "description": "a"], "1": ["@type": "AppPassword", "description": "b2"],
        ]
        // Item 0 went on the server: what was item 1 is item 0 now.
        let moved: JSONValue = ["0": ["@type": "AppPassword", "description": "b", "secret": "****"]]
        #expect(AdminDraft.carry(edited, sent: sent, fresh: moved) == edited)
        // Switched to another variant while the save was on its way.
        let before: JSONValue = ["@type": "Plain", "user": "x"]
        let switched: JSONValue = ["@type": "OAuth", "token": "t"]
        let fresh: JSONValue = ["@type": "Plain", "user": "x", "createdAt": "2026-12-10T10:00:00Z"]
        #expect(AdminDraft.carry(switched, sent: before, fresh: fresh) == switched)
        // Another admin added one at the end: the edit goes on top, and
        // theirs stays (not removed by saving the list as it was here).
        let appended: JSONValue = [
            "0": ["@type": "AppPassword", "description": "a", "secret": "****"],
            "1": ["@type": "AppPassword", "description": "b", "secret": "****"],
            "2": ["@type": "AppPassword", "description": "c", "secret": "****"],
        ]
        #expect(
            AdminDraft.carry(edited, sent: sent, fresh: appended) == [
                "0": ["@type": "AppPassword", "description": "a", "secret": "****"],
                "1": ["@type": "AppPassword", "description": "b2", "secret": "****"],
                "2": ["@type": "AppPassword", "description": "c", "secret": "****"],
            ])
    }

    @Test func knowsWhenASaveRenumbersAList() {
        let three: JSONValue = ["0": "a", "1": "b", "2": "c"]
        #expect(!AdminDraft.willRenumber(three))
        #expect(AdminDraft.willRenumber(three.removingListItems(atOffsets: [0])))
        #expect(AdminDraft.willRenumber(three.removingListItems(atOffsets: [1])))
        // The last item goes without moving any other.
        #expect(!AdminDraft.willRenumber(three.removingListItems(atOffsets: [2])))
        #expect(!AdminDraft.willRenumber(three.appendingListItem("d")))
        // Only the list's own keys: not a gapped list inside an item.
        #expect(!AdminDraft.willRenumber(["0": ["inner": ["0": "a", "2": "c"]]]))
    }

    @Test func doesNotSendARemovalTwice() {
        let three: JSONValue = ["0": ["name": "a"], "1": ["name": "b"], "2": ["name": "c"]]
        var draft = AdminDraft(["credentials": three, "description": "old"])
        draft.current = ["credentials": three.removingListItems(atOffsets: [0]), "description": "new"]
        #expect(draft.removesListItems)
        // After an answer that never came: the list as it was, the rest kept.
        let kept = draft.keepingListsAsTheyWere()
        #expect(!kept.removesListItems)
        #expect(kept.patch == ["description": "new"])
        // Adding or editing an item is safe to send again.
        var added = AdminDraft(["credentials": three])
        added.current = ["credentials": three.appendingListItem(["name": "d"])]
        #expect(!added.removesListItems)
        // A map or set with numbers for keys is not a list.
        var chats = AdminDraft(["chatIds": ["-1001": true, "-1002": true]])
        chats.current = ["chatIds": ["-1001": true]]
        #expect(!chats.removesListItems)
        // Only a refusal means nothing was applied.
        #expect(!AdminError.isRefusal(JMAPError.method(MethodError(type: "serverPartialFail"))))
        #expect(AdminError.isRefusal(JMAPError.method(MethodError(type: "invalidArguments"))))
        #expect(!AdminError.isRefusal(JMAPError.http(status: 408, problem: nil)))
        #expect(AdminError.isRefusal(AdminError.rejected(SetError(type: "invalidPatch"))))
        #expect(AdminError.isRefusal(JMAPError.http(status: 400, problem: nil)))
        #expect(!AdminError.isRefusal(JMAPError.transport("The network connection was lost.")))
        #expect(!AdminError.isRefusal(JMAPError.http(status: 502, problem: nil)))
        #expect(!AdminError.isRefusal(URLError(.timedOut)))
    }

    @Test func choosesAccountsFromTheirViews() throws {
        let list = try #require(schema.pickerList(for: "x:Account"))
        #expect(list.filtersStatic.isEmpty)
        #expect(list.columns.first?.name == "emailAddress")
        #expect(schema.list(for: "x:Account") == nil)
    }

    @Test func showsNumbersWithoutRounding() {
        #expect(AdminFormat.number(0.123456789) == "0.123456789")
        #expect(AdminFormat.number(42) == "42")
        #expect(Double(AdminFormat.number(1.0 / 3.0)) == 1.0 / 3.0)
    }

    @Test func searchesWithTheFilterTheListHas() throws {
        #expect(schema.list(for: "x:Domain")?.searchField == "text")
        #expect(schema.list(for: "x:Role")?.searchField == "description")
    }
    @Test func readsStalwartLists() {
        let list: JSONValue = ["10": "k", "2": "c", "0": "a", "1": "b"]
        #expect(list.listItems == ["a", "b", "c", "k"])
        #expect(JSONValue.list(["a", "b"]) == ["0": "a", "1": "b"])
        let set: JSONValue = ["b.test": true, "a.test": true]
        #expect(set.setMembers == ["a.test", "b.test"])
    }

    @Test func formatsDurationsAndSizes() {
        #expect(AdminFormat.duration(milliseconds: 3_600_000) == "1 小时")
        #expect(AdminFormat.duration(milliseconds: 90_000) == "1.5 分钟")
        #expect(AdminFormat.size(bytes: 10 * 1024 * 1024) == "10 MB")
        #expect(ValueUnit.best(for: 7_776_000_000, in: ValueUnit.durations).label == "天")
        #expect(ValueUnit.best(for: 90_000, in: ValueUnit.durations).label == "秒")
    }

    @Test func summarizesByType() {
        #expect(schema.summary(true, type: .boolean) == "是")
        #expect(
            schema.summary(["@type": "Manual"], type: .object(name: "x:CertificateManagement", nullable: false))
                == "Manual TLS certificate management")
        #expect(schema.summary(.string(maskedSecret), type: .string(format: .secret, nullable: false, maxLength: nil)) == "已设置")
        #expect(schema.summary(nil, type: .boolean) == "—")
        #expect(schema.summary(60_000, type: .number(format: .duration, nullable: false, min: nil, max: nil)) == "1 分钟")
    }

    @Test func sendsOnlyWhatChanged() {
        var draft = AdminDraft([
            "id": "b", "name": "example.com", "description": "Old", "aliases": [:],
            "secretKey": ["@type": "Value", "secret": .string(maskedSecret), "label": "a"],
        ])
        #expect(draft.patch.isEmpty)
        var object = draft.current.objectValue!
        object["description"] = "New"
        object["aliases"] = ["alias.test": true]
        object["secretKey"] = ["@type": "Value", "secret": .string(maskedSecret), "label": "b"]
        object["name"] = nil
        draft.current = .object(object)
        #expect(
            draft.patch == [
                "description": "New", "aliases": ["alias.test": true], "name": .null,
                // The masked secret stays out; the field beside it goes as a pointer.
                "secretKey/label": "b",
            ])
        draft.saved(draft.current.objectValue!)
        #expect(!draft.isChanged)
    }

    @Test func sendsAChangedVariantWhole() {
        let draft = {
            var draft = AdminDraft(["store": ["@type": "S3", "secretKey": .string(maskedSecret), "bucket": "a"]])
            draft.current = ["store": ["@type": "FileSystem", "secretKey": .string(maskedSecret), "path": "/x"]]
            return draft
        }()
        // Whole, but without the masked secret: "****" would be saved as
        // the new kind's key (docs/ADMIN.md).
        #expect(draft.patch == ["store": ["@type": "FileSystem", "path": "/x"]])
    }

    @Test func leavesMaskedSecretsOutOfNewItems() {
        let draft = AdminDraft(["name": "x", "secret": .string(maskedSecret), "id": "tmp"])
        #expect(draft.creation == ["name": "x"])
    }
}

@Suite("Admin schema store")
struct AdminSchemaStoreTests {
    @Test func downloadsOnceAndCachesByHash() async throws {
        let schemaData = try Fixture.data("admin_schema.json")
        let transport = MockTransport(headers: { request in
            switch request.url?.path {
            case "/api/schema": return (302, Data(), ["Location": "/api/schema/abc123"])
            case "/api/schema/abc123": return (200, schemaData, [:])
            default: return (404, Data(), [:])
            }
        })
        let client = JMAPClient(
            sessionURL: fixtureSessionURL, authenticator: BasicAuthenticator(username: "a", password: "b"),
            transport: transport)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = AdminSchemaStore(directory: directory)
        let first = try await store.schema(using: client)
        #expect(first.objects.count > 150)
        #expect(transport.requests.compactMap(\.url?.path) == ["/api/schema", "/api/schema/abc123"])
        #expect(transport.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") != nil })

        // A new store (the next launch) reads the file instead.
        let again = try await AdminSchemaStore(directory: directory).schema(using: client)
        #expect(again.objects.count == first.objects.count)
        #expect(transport.requests.compactMap(\.url?.path).filter { $0 == "/api/schema/abc123" }.count == 1)
    }

    @Test func keysTheCacheOnTheLastPathComponent() {
        #expect(AdminSchemaStore.cacheKey("/api/schema/KouQJJ0fp_Jso-3k") == "KouQJJ0fp_Jso-3k")
        #expect(AdminSchemaStore.cacheKey("/api/schema/../../x") == "x")
        // Kept apart per server (#73).
        let one = AdminSchemaStore.cacheKey("/api/schema/abc", server: URL(string: "https://mail.example.org/jmap/session"))
        let two = AdminSchemaStore.cacheKey("/api/schema/abc", server: URL(string: "https://evil.example.net:8443/"))
        #expect(one == "mail-example-org_abc")
        #expect(two == "evil-example-net-8443_abc")
    }
}

@Suite("Admin self-protection")
struct AdminSelfTests {
    /// Account "c" in domain "b" and group "d", with role "b".
    private let me = AdminSelf(accountId: "c", domainId: "b", roleIds: ["b"], groupIds: ["d"])

    /// As 1.2.4 returns them, read the way Keel reads them: the account,
    /// its groups, the roles, the roles those extend
    /// (`scripts/capture-fixtures.py admin_self`). The user has role "d" and
    /// is in group "c", whose role "c" extends role "b".
    @Test func readsWhatTheAccountStandsOn() throws {
        let fixture = try JMAPCoding.decoder.decode(JSONValue.self, from: Fixture.data("admin_self.json"))
        func list(_ key: String) -> [JSONValue] {
            fixture[key]?["methodResponses"]?.arrayValue?.first?.arrayValue?[1]["list"]?.arrayValue ?? []
        }
        let account = try #require(list("account").first)
        var me = AdminSelf(accountId: try #require(account["id"]?.stringValue), account: account)
        #expect(me == AdminSelf(accountId: "d", domainId: "b", roleIds: ["d"], groupIds: ["c"]))
        for group in list("groups") { me.include(group: group) }
        #expect(me.roleIds == ["c", "d"])
        #expect(me.include(roles: list("roles")) == ["b"])
        #expect(me.include(roles: list("extended")).isEmpty)
        #expect(me.roleIds == ["b", "c", "d"])

        // A built-in role names no role objects.
        let user = try #require(list("builtin").first)
        #expect(user["roles"]?["@type"]?.stringValue == "User")
        #expect(AdminSelf(accountId: "b", account: user).roleIds.isEmpty)
        // The recovery admin has no account of its own.
        #expect(AdminSelf(accountId: "d333333", account: nil) == AdminSelf(accountId: "d333333"))
    }

    /// The server won't show a sub-admin its own account: every role,
    /// domain and tenant is kept as if it were its own (#73).
    @Test func keepsEverythingWhenItCantSeeItself() {
        let blind = AdminSelf(accountId: "c", unknown: true)
        #expect(blind.protection("x:Role", id: "z") == AdminSelf.unknownNote)
        #expect(blind.protection("x:Domain", id: "z") == AdminSelf.unknownNote)
        #expect(blind.protection("x:Tenant", id: "z") == AdminSelf.unknownNote)
        #expect(blind.protection("x:Account", id: "c") != nil)
        #expect(blind.protection("x:Account", id: "z") == nil)
        #expect(blind.lockedFields("x:Domain", id: "z").contains("directoryId"))
        #expect(blind.lockedFields("x:Role", id: "z").contains("enabledPermissions"))
        // Knowing itself, only its own are kept.
        #expect(me.protection("x:Role", id: "z") == nil)
        #expect(me.lockedFields("x:Domain", id: "b").contains("directoryId"))
    }

    @Test func keepsItsFoundationsFromBeingDeleted() {
        #expect(me.protection("x:Account", id: "c") != nil)
        #expect(me.protection("x:Account", id: "d") != nil)
        #expect(me.protection("x:Domain", id: "b") != nil)
        #expect(me.protection("x:Role", id: "b") != nil)
        // Ids are per object: another account "b" is fair game.
        #expect(me.protection("x:Account", id: "b") == nil)
        #expect(me.protection("x:Domain", id: "c") == nil)
        #expect(me.protection("x:MailingList", id: "c") == nil)
    }

    /// The captured answers, in the order `load` reads them; past the last
    /// one the server is unreachable.
    private func loading(_ answers: [String]) -> AdminService {
        let queue = Queue(answers)
        let transport = MockTransport { request in
            guard request.httpMethod == "POST" else { return (200, try Fixture.data("session.json")) }
            guard let key = queue.next() else { throw URLError(.notConnectedToInternet) }
            let response =
                key == "forbidden"
                ? try JMAPCoding.decoder.decode(JSONValue.self, from: Fixture.data("admin_forbidden.json"))
                : try JMAPCoding.decoder.decode(JSONValue.self, from: Fixture.data("admin_self.json"))[key]!
            // Keel numbers its calls c0, c1…; each of these requests has one.
            let call = response["methodResponses"]!.arrayValue![0].arrayValue!
            let json: JSONValue = [
                "methodResponses": [[call[0], call[1], "c0"]], "sessionState": response["sessionState"]!,
            ]
            return (200, try JMAPCoding.encoder.encode(json))
        }
        let client = JMAPClient(
            sessionURL: fixtureSessionURL, authenticator: BasicAuthenticator(username: "a", password: "b"),
            transport: transport)
        return AdminService(client: client, accountId: "d")
    }

    private final class Queue: @unchecked Sendable {
        private var items: [String]
        private let lock = NSLock()
        init(_ items: [String]) { self.items = items }
        func next() -> String? { lock.withLock { items.isEmpty ? nil : items.removeFirst() } }
    }

    @Test func loadsWhatTheAccountStandsOn() async throws {
        let me = try await AdminSelf.load(
            accountId: "d", using: loading(["account", "groups", "roles", "extended"]))
        #expect(me == AdminSelf(accountId: "d", domainId: "b", roleIds: ["b", "c", "d"], groupIds: ["c"]))
    }

    /// Not allowed to read accounts: nothing to protect beyond the account.
    @Test func anAccountThatCannotReadAccountsKeepsOnlyItself() async throws {
        let me = try await AdminSelf.load(accountId: "d", using: loading(["forbidden"]))
        // Its own groups, roles and domain are not known: kept all round.
        #expect(me == AdminSelf(accountId: "d", unknown: true))
    }

    /// The network failing half way does not open the admin with less
    /// protected than there is.
    @Test func aFailedReadIsNotTakenForNothingToProtect() async throws {
        await #expect(throws: (any Error).self) {
            _ = try await AdminSelf.load(accountId: "d", using: loading(["account"]))
        }
    }

    @Test func locksItsOwnRights() {
        #expect(
            me.lockedFields("x:Account", id: "c")
                == ["roles", "permissions", "memberGroupIds", "domainId", "name", "credentials", "memberTenantId"])
        #expect(me.lockedFields("x:Domain", id: "b") == ["enable", "name", "directoryId"])
        #expect(me.lockedFields("x:Domain", id: "c").isEmpty)
        #expect(me.lockedFields("x:Account", id: "d") == ["roles", "permissions"])
        #expect(me.lockedFields("x:Role", id: "b").contains("enabledPermissions"))
        #expect(me.lockedFields("x:Account", id: "b").isEmpty)
        // Each locked name is a real field.
        for name in me.lockedFields("x:Account", id: "c") {
            #expect(schema.fields["x:UserAccount"]?.properties[name] != nil, "\(name)")
        }
        for name in me.lockedFields("x:Domain", id: "b") {
            #expect(schema.fields["x:Domain"]?.properties[name] != nil, "\(name)")
        }
        for name in me.lockedFields("x:Role", id: "b") {
            #expect(schema.fields["x:Role"]?.properties[name] != nil, "\(name)")
        }
    }
}
