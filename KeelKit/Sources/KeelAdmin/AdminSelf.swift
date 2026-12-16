import JMAP

/// What the signed-in account's rights stand on: the account itself, its
/// domain, the groups it is in, and every custom role it gets, directly,
/// through a group or through another role. Stalwart lets an admin
/// delete any of them, or take away their own roles and permissions, and
/// then nothing on the phone can undo it. Keel keeps those out of reach.
///
/// The JMAP account id and the `x:Account` id are the same number.
public struct AdminSelf: Sendable, Equatable {
    public var accountId: String
    public var domainId: String?
    public var roleIds: Set<String>
    public var groupIds: Set<String>
    /// Enterprise: the tenant the account belongs to.
    public var tenantId: String?
    /// The server wouldn't show the account its own `x:Account` (no right
    /// to read accounts): what its rights stand on isn't known, so every
    /// role, domain and tenant is kept as if it were its own (#73).
    public var unknown: Bool

    public init(
        accountId: String, domainId: String? = nil, roleIds: Set<String> = [], groupIds: Set<String> = [],
        tenantId: String? = nil, unknown: Bool = false
    ) {
        self.unknown = unknown
        self.accountId = accountId
        self.domainId = domainId
        self.roleIds = roleIds
        self.groupIds = groupIds
        self.tenantId = tenantId
    }

    /// From the account's own `x:Account` (`domainId`, `roles`,
    /// `memberGroupIds`). The recovery admin has none: nothing to protect.
    public init(accountId: String, account: JSONValue?) {
        self.init(accountId: accountId)
        guard let account else { return }
        domainId = account["domainId"]?.stringValue
        roleIds = Self.ids(account["roles"]?["roleIds"])
        groupIds = Self.ids(account["memberGroupIds"])
        tenantId = account["memberTenantId"]?.stringValue
    }

    /// The properties `init(accountId:account:)` reads.
    public static let properties = ["domainId", "roles", "memberGroupIds", "memberTenantId"]

    /// The custom roles of a group the account is in (its `roles`).
    public mutating func include(group: JSONValue) {
        roleIds.formUnion(Self.ids(group["roles"]?["roleIds"]))
    }

    /// The roles these roles extend (their `roleIds`). Returns the ones not
    /// known yet, to read next.
    @discardableResult
    public mutating func include(roles: [JSONValue]) -> Set<String> {
        let extended = roles.reduce(into: Set<String>()) { $0.formUnion(Self.ids($1["roleIds"])) }
        let new = extended.subtracting(roleIds)
        roleIds.formUnion(new)
        return new
    }

    /// The custom roles its tenant gives (its `roles`).
    public mutating func include(tenant: JSONValue) {
        roleIds.formUnion(Self.ids(tenant["roles"]?["roleIds"]))
    }

    /// Reads all of it: the account, its groups' and tenant's roles, and the roles those
    /// extend, as deep as they go. What the server refuses to show (an
    /// account without the right to read accounts or roles, which cannot
    /// change them either) is left out; the account itself is always
    /// protected. Anything else that goes wrong (the network) throws: the
    /// admin does not open with less protected than there is.
    public static func load(accountId: String, using service: AdminService) async throws -> AdminSelf {
        var refused = false
        func read(_ objectName: String, _ ids: Set<String>, _ properties: [String]) async throws -> [JSONValue] {
            do {
                return try await service.get(objectName, ids: ids.sorted(), properties: properties)
            } catch JMAPError.method(let error) where Self.refusals.contains(error.type) {
                refused = true
                return []
            }
        }
        guard let account = try await read("x:Account", [accountId], properties).first else {
            // Not there at all: the recovery admin, which stands on nothing.
            // Not shown: unknown, so kept safe.
            return AdminSelf(accountId: accountId, unknown: refused)
        }
        var me = AdminSelf(accountId: accountId, account: account)
        if !me.groupIds.isEmpty {
            for group in try await read("x:Account", me.groupIds, ["roles"]) { me.include(group: group) }
        }
        if let tenantId = me.tenantId {
            for tenant in try await read("x:Tenant", [tenantId], ["roles"]) { me.include(tenant: tenant) }
        }
        var next = me.roleIds
        // A cycle ends: only roles not seen yet are read again.
        while !next.isEmpty {
            let roles = try await read("x:Role", next, ["roleIds"])
            if roles.isEmpty { break }
            next = me.include(roles: roles)
        }
        return me
    }

    /// What the server says to an account that may not read these: not a
    /// failure of its own (`serverUnavailable`), which throws.
    static let refusals: Set<String> = ["forbidden", "accountNotFound", "unknownMethod"]

    /// Why this item can't be deleted from Keel; nil when it can.
    public func protection(_ objectName: String, id: String) -> String? {
        switch objectName {
        case "x:Account" where id == accountId:
            return String(localized: "这是你正在用的账号，删掉它就再也登录不上了。")
        case "x:Account" where groupIds.contains(id):
            return String(localized: "你的账号在这个群组里，管理权限可能来自它。")
        case "x:Domain" where id == domainId:
            return String(localized: "你的账号在这个域名下，删掉它你的账号也会受影响。")
        case "x:Role" where roleIds.contains(id):
            return String(localized: "你的账号用着这个角色，删掉它可能就没有管理权限了。")
        case "x:Tenant" where id == tenantId:
            return String(localized: "你的账号属于这个租户，删掉它你的账号也会受影响。")
        case "x:Role" where unknown, "x:Domain" where unknown, "x:Tenant" where unknown:
            return Self.unknownNote
        default:
            return nil
        }
    }

    /// Why nothing an account's rights may stand on is deleted when the
    /// server won't show the account itself.
    public static let unknownNote = String(
        localized: "读不到你自己的账号（缺少读取账号的权限），没法确认你的权限是不是靠着它。要删请用网页后台或别的管理员账号。")

    /// Fields shown but not changed from Keel: what gives this item's
    /// rights to the signed-in account. The account's own domain is one:
    /// moved, the new domain wouldn't be protected until the admin reloads.
    public func lockedFields(_ objectName: String, id: String) -> Set<String> {
        switch objectName {
        case "x:Account" where id == accountId:
            // Also how it signs in: its name and its passwords.
            return ["roles", "permissions", "memberGroupIds", "domainId", "name", "credentials", "memberTenantId"]
        case "x:Account" where groupIds.contains(id):
            return ["roles", "permissions"]
        case "x:Role" where roleIds.contains(id):
            return ["enabledPermissions", "disabledPermissions", "roleIds"]
        case "x:Domain" where id == domainId || unknown:
            // Turned off, renamed or moved to another directory, the
            // account no longer signs in.
            return ["enable", "name", "directoryId"]
        case "x:Tenant" where id == tenantId || unknown:
            // Its roles and permissions may be where the account's come from.
            return ["roles", "permissions"]
        case "x:Role" where unknown:
            return ["enabledPermissions", "disabledPermissions", "roleIds"]
        default:
            return []
        }
    }

    /// The footer under locked fields.
    public static let lockedNote = String(localized: "你自己的登录名、密码、域名、租户、角色和权限要用网页后台或别的管理员账号改，免得把自己锁在外面。")

    /// `{"b": true}`, or a plain list.
    private static func ids(_ value: JSONValue?) -> Set<String> {
        if let object = value?.objectValue {
            return Set(object.filter { $0.value.boolValue != false }.keys)
        }
        if case .array(let items)? = value { return Set(items.compactMap(\.stringValue)) }
        return []
    }
}
