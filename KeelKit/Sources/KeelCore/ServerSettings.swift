import Foundation
import JMAP

/// What this account can change on the server from Keel. Capabilities
/// follow the account's permissions and, with OAuth, the granted scopes.
public struct ServerFeatures: Codable, Sendable, Equatable {
    public var vacation: Bool
    /// Rules and app passwords: Stalwart's management API.
    public var management: Bool

    public init(vacation: Bool, management: Bool) {
        self.vacation = vacation
        self.management = management
    }

    public static let none = ServerFeatures(vacation: false, management: false)
}

extension MailService {
    public func serverFeatures() async -> ServerFeatures {
        guard let session = try? await client.currentEndpoints().session else { return .none }
        return ServerFeatures(
            vacation: session.supports(Capability.vacationResponse)
                || session.account(accountId, supports: Capability.vacationResponse),
            management: session.account(accountId, supports: Capability.stalwart)
        )
    }

    // MARK: Vacation response

    public func vacationResponse() async throws -> VacationResponse {
        var builder = RequestBuilder(using: [Capability.mail, Capability.vacationResponse])
        let get = builder.call(
            "VacationResponse/get", ["accountId": .string(accountId), "ids": nil],
            as: GetResponse<VacationResponse>.self)
        return try await client.send(builder).get(get).list.first ?? VacationResponse()
    }

    public func setVacationResponse(_ vacation: VacationResponse) async throws {
        var builder = RequestBuilder(using: [Capability.mail, Capability.vacationResponse])
        let set = builder.call(
            "VacationResponse/set",
            ["accountId": .string(accountId), "update": [vacation.id: .object(vacation.patch)]],
            as: SetResponse.self)
        if let error = try await client.send(builder).get(set).firstError { throw MailError.rejected(error) }
    }

    // MARK: Rules

    /// In the order they run.
    public func mailRules() async throws -> [MailRule] {
        var builder = RequestBuilder(using: [Capability.stalwart])
        let get = builder.call(
            "x:MailRule/get", Args.get(accountId: accountId, properties: MailRule.properties),
            as: GetResponse<MailRule>.self)
        return try await client.send(builder).get(get).list.sorted { $0.position < $1.position }
    }

    /// Creates the rule (`isNew`) or replaces its name, conditions and
    /// actions. Returns its id.
    @discardableResult
    /// Makes a rule, or changes what an existing one tests and does. An
    /// update leaves its switch and place alone: those have their own
    /// calls, and an edit saved late must not undo a newer switch.
    public func saveMailRule(_ rule: MailRule, isNew: Bool) async throws -> String {
        let contents: [String: JSONValue] = ["name": .string(rule.name), "conditions": rule.conditions, "actions": rule.actions]
        if isNew {
            var object = contents
            object["isEnabled"] = .bool(rule.isEnabled)
            object["position"] = .int(rule.position)
            let response = try await manage("MailRule", ["create": ["rule": .object(object)]])
            guard let id = response.createdId("rule") else { throw MailError.rejected(SetError(type: "notCreated")) }
            return id
        }
        try await manage("MailRule", ["update": [rule.id: .object(contents)]])
        return rule.id
    }

    public func setMailRule(_ id: String, enabled: Bool) async throws {
        try await manage("MailRule", ["update": [id: ["isEnabled": .bool(enabled)]]])
    }

    public func destroyMailRule(_ id: String) async throws {
        try await manage("MailRule", ["destroy": .strings([id])])
    }

    // MARK: App passwords

    /// Newest first.
    public func appPasswords() async throws -> [AppPassword] {
        var builder = RequestBuilder(using: [Capability.stalwart])
        let get = builder.call(
            "x:AppPassword/get", Args.get(accountId: accountId, properties: AppPassword.properties),
            as: GetResponse<AppPassword>.self)
        return try await client.send(builder).get(get).list
            .sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
    }

    /// The server makes up the secret and returns it this once.
    public func createAppPassword(named name: String) async throws -> (id: String, secret: String) {
        let response = try await manage("AppPassword", ["create": ["password": ["description": .string(name)]]])
        guard let created = response.created?["password"], let id = created["id"]?.stringValue,
            let secret = created["secret"]?.stringValue
        else { throw MailError.rejected(SetError(type: "notCreated")) }
        return (id, secret)
    }

    /// Whatever signs in with it stops working right away.
    public func revokeAppPassword(_ id: String) async throws {
        try await manage("AppPassword", ["destroy": .strings([id])])
    }

    // MARK: Masked addresses

    /// In the order of `MaskedEmail.sorted`.
    public func maskedEmails(now: Date = Date()) async throws -> [MaskedEmail] {
        var builder = RequestBuilder(using: [Capability.stalwart])
        let get = builder.call(
            "x:MaskedEmail/get", Args.get(accountId: accountId, properties: MaskedEmail.properties),
            as: GetResponse<MaskedEmail>.self)
        return MaskedEmail.sorted(try await client.send(builder).get(get).list, now: now)
    }

    /// The server makes up the address, starting with `prefix` when given
    /// (see `TempMail.randomPrefix`). With `expiresAt` it is temporary.
    public func createMaskedEmail(
        description: String, expiresAt: Date?, prefix: String? = nil
    ) async throws -> MaskedEmail {
        var properties: [String: JSONValue] = [:]
        if let prefix { properties["emailPrefix"] = .string(prefix) }
        let description = description.trimmingCharacters(in: .whitespacesAndNewlines)
        if !description.isEmpty { properties["description"] = .string(description) }
        if let expiresAt { properties["expiresAt"] = .string(JMAPCoding.formatDate(expiresAt)) }
        let response = try await manage("MaskedEmail", ["create": ["masked": .object(properties)]])
        guard let created = response.created?["masked"], let id = created["id"]?.stringValue else {
            throw MailError.rejected(SetError(type: "notCreated"))
        }
        if let email = created["email"]?.stringValue {
            return MaskedEmail(
                id: id, email: email, description: description.isEmpty ? nil : description, createdAt: Date(),
                expiresAt: expiresAt)
        }
        // The address is set by the server; ask for it when the answer to
        // the create left it out.
        guard let made = try await maskedEmails().first(where: { $0.id == id }) else {
            throw MailError.rejected(SetError(type: "notFound"))
        }
        return made
    }

    /// A disabled address turns mail away until it is enabled again.
    public func setMaskedEmail(_ id: String, enabled: Bool) async throws {
        try await manage("MaskedEmail", ["update": [id: ["enable": .bool(enabled)]]])
    }

    /// Mail to the address is turned away from now on.
    public func destroyMaskedEmail(_ id: String) async throws {
        try await manage("MaskedEmail", ["destroy": .strings([id])])
    }

    /// Removes the temporary addresses Keel made that expired before
    /// `cutoff`, and returns their ids. Expired ones still
    /// count against the server's limit.
    @discardableResult
    public func clearExpiredTemporaryAddresses(
        among addresses: [MaskedEmail]? = nil, before cutoff: Date = Date()
    ) async throws -> Set<String> {
        let all: [MaskedEmail]
        if let addresses {
            all = addresses
        } else {
            all = try await maskedEmails()
        }
        let ids = all.filter { TempMail.isOurs($0) && ($0.expiresAt ?? cutoff) < cutoff }.map(\.id)
        guard !ids.isEmpty else { return [] }
        // In as many requests as the server's limit asks for.
        for chunk in Self.chunks(ids, size: await limits().maxObjectsInSet) {
            try await manage("MaskedEmail", ["destroy": .strings(chunk)])
        }
        return Set(ids)
    }

    @discardableResult
    private func manage(_ object: String, _ arguments: [String: JSONValue]) async throws -> SetResponse {
        var arguments = arguments
        arguments["accountId"] = .string(accountId)
        var builder = RequestBuilder(using: [Capability.stalwart])
        let set = builder.call("x:\(object)/set", arguments, as: SetResponse.self)
        let response = try await client.send(builder).get(set)
        if let error = response.firstError { throw MailError.rejected(error) }
        return response
    }
}

/// The rules Keel edits: one test on the sender, the recipients or the
/// subject, then move, mark read and/or flag. Rules beyond that, made in the
/// web admin, can still be switched on and off or deleted.
public struct SimpleRule: Equatable, Sendable {
    public enum Field: String, CaseIterable, Sendable {
        case from = "From"
        case recipient = "ToOrCc"
        case subject = "Subject"
    }

    public enum Match: String, CaseIterable, Sendable {
        case contains
        case `is`
    }

    public var name: String
    public var field: Field
    public var match: Match
    public var value: String
    /// A mailbox id.
    public var moveTo: String?
    public var markRead: Bool
    public var flag: Bool

    public init(
        name: String = "", field: Field = .from, match: Match = .contains, value: String = "",
        moveTo: String? = nil, markRead: Bool = false, flag: Bool = false
    ) {
        self.name = name
        self.field = field
        self.match = match
        self.value = value
        self.moveTo = moveTo
        self.markRead = markRead
        self.flag = flag
    }

    /// The rule as this form shows it, or nil when it does more.
    public init?(_ rule: MailRule) {
        guard let conditions = rule.conditions.objectValue,
            let all = conditions["matchAll"]?.objectValue, all.count == 1,
            (conditions["matchAny"]?.objectValue ?? [:]).isEmpty,
            (conditions["matchNone"]?.objectValue ?? [:]).isEmpty,
            let test = all.values.first?.objectValue,
            Set(test.keys).isSubset(of: ["@type", "operator", "values"]),
            let field = test["@type"]?.stringValue.flatMap(Field.init(rawValue:)),
            let match = test["operator"]?.stringValue.flatMap(Match.init(rawValue:)),
            let values = test["values"]?.objectValue, values.count == 1, let value = values.keys.first,
            let actions = rule.actions.objectValue
        else { return nil }
        var moveTo: String?
        var keywords: Set<String> = []
        for (key, action) in actions {
            switch key {
            case "moveTo":
                let ids = action.objectValue ?? [:]
                guard ids.count <= 1 else { return nil }
                moveTo = ids.keys.first
            case "addKeywords":
                keywords = Set((action.objectValue ?? [:]).keys)
                guard keywords.isSubset(of: [Keyword.seen, Keyword.flagged]) else { return nil }
            default:
                // Anything else has to be unset.
                guard action == .null || action == false || action == [:] else { return nil }
            }
        }
        self.init(
            name: rule.name, field: field, match: match, value: value, moveTo: moveTo,
            markRead: keywords.contains(Keyword.seen), flag: keywords.contains(Keyword.flagged))
    }

    /// Something to test and something to do.
    public var isComplete: Bool {
        !value.trimmingCharacters(in: .whitespaces).isEmpty && (moveTo != nil || markRead || flag)
    }

    public var conditions: JSONValue {
        let test: JSONValue = [
            "@type": .string(field.rawValue), "operator": .string(match.rawValue),
            "values": .idSet([value.trimmingCharacters(in: .whitespaces)]),
        ]
        return ["matchAll": ["0": test], "matchAny": [:], "matchNone": [:]]
    }

    /// Every action, so saving over a rule leaves nothing else behind.
    public var actions: JSONValue {
        var keywords: [String] = []
        if markRead { keywords.append(Keyword.seen) }
        if flag { keywords.append(Keyword.flagged) }
        return [
            "addKeywords": .idSet(keywords), "removeKeywords": [:], "clearKeywords": false,
            "setImportance": nil, "redirect": nil, "reply": nil, "copyTo": [:],
            "moveTo": .idSet(moveTo.map { [$0] } ?? []), "discard": false, "reject": nil,
            "stopProcessing": false,
        ]
    }

    /// The rule to save, keeping the id, position and switch of `existing`.
    public func rule(existing: MailRule?, position: Int) -> MailRule {
        MailRule(
            id: existing?.id ?? "", name: name.trimmingCharacters(in: .whitespaces),
            isEnabled: existing?.isEnabled ?? true, position: existing?.position ?? position,
            conditions: conditions, actions: actions)
    }
}
