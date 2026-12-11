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

    public init(accountId: String, domainId: String? = nil, roleIds: Set<String> = [], groupIds: Set<String> = []) {
        self.accountId = accountId
        self.domainId = domainId
        self.roleIds = roleIds
        self.groupIds = groupIds
    }

    /// From the account's own `x:Account` (`domainId`, `roles`,
    /// `memberGroupIds`). The recovery admin has none: nothing to protect.
    public init(accountId: String, account: JSONValue?) {
        self.init(accountId: accountId)
        guard let account else { return }
        domainId = account["domainId"]?.stringValue
        roleIds = Self.ids(account["roles"]?["roleIds"])
        groupIds = Self.ids(account["memberGroupIds"])
    }

    /// The properties `init(accountId:account:)` reads.
    public static let properties = ["domainId", "roles", "memberGroupIds"]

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

    /// Reads all of it: the account, its groups' roles, and the roles those
    /// extend, as deep as they go. What can't be read is left out; the
    /// account itself is always protected.
    public static func load(accountId: String, using service: AdminService) async -> AdminSelf {
        guard let account = try? await service.get("x:Account", ids: [accountId], properties: properties).first
        else { return AdminSelf(accountId: accountId) }
        var me = AdminSelf(accountId: accountId, account: account)
        if !me.groupIds.isEmpty,
            let groups = try? await service.get("x:Account", ids: me.groupIds.sorted(), properties: ["roles"])
        {
            for group in groups { me.include(group: group) }
        }
        var next = me.roleIds
        // A cycle ends: only roles not seen yet are read again.
        while !next.isEmpty,
            let roles = try? await service.get("x:Role", ids: next.sorted(), properties: ["roleIds"])
        {
            next = me.include(roles: roles)
        }
        return me
    }

    /// Why this item can't be deleted from Keel; nil when it can.
    public func protection(_ objectName: String, id: String) -> String? {
        switch objectName {
        case "x:Account" where id == accountId:
            return "这是你正在用的账号，删掉它就再也登录不上了。"
        case "x:Account" where groupIds.contains(id):
            return "你的账号在这个群组里，管理权限可能来自它。"
        case "x:Domain" where id == domainId:
            return "你的账号在这个域名下，删掉它你的账号也会受影响。"
        case "x:Role" where roleIds.contains(id):
            return "你的账号用着这个角色，删掉它可能就没有管理权限了。"
        default:
            return nil
        }
    }

    /// Fields shown but not changed from Keel: what gives this item's
    /// rights to the signed-in account. The account's own domain is one:
    /// moved, the new domain wouldn't be protected until the admin reloads.
    public func lockedFields(_ objectName: String, id: String) -> Set<String> {
        switch objectName {
        case "x:Account" where id == accountId:
            return ["roles", "permissions", "memberGroupIds", "domainId"]
        case "x:Account" where groupIds.contains(id):
            return ["roles", "permissions"]
        case "x:Role" where roleIds.contains(id):
            return ["enabledPermissions", "disabledPermissions", "roleIds"]
        default:
            return []
        }
    }

    /// The footer under locked fields.
    public static let lockedNote = "你自己的域名、角色和权限要用网页后台或别的管理员账号改，免得把自己锁在外面。"

    /// `{"b": true}`, or a plain list.
    private static func ids(_ value: JSONValue?) -> Set<String> {
        if let object = value?.objectValue {
            return Set(object.filter { $0.value.boolValue != false }.keys)
        }
        if case .array(let items)? = value { return Set(items.compactMap(\.stringValue)) }
        return []
    }
}
