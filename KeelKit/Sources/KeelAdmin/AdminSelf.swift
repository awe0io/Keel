import JMAP

/// What the signed-in account's rights stand on: the account itself, its
/// domain, its custom roles and the groups it is in. Stalwart lets an admin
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
    /// rights to the signed-in account.
    public func lockedFields(_ objectName: String, id: String) -> Set<String> {
        switch objectName {
        case "x:Account" where id == accountId:
            return ["roles", "permissions", "memberGroupIds"]
        case "x:Account" where groupIds.contains(id):
            return ["roles", "permissions"]
        case "x:Role" where roleIds.contains(id):
            return ["enabledPermissions", "disabledPermissions", "roleIds"]
        default:
            return []
        }
    }

    /// The footer under locked fields.
    public static let lockedNote = "你自己的角色和权限要用网页后台或别的管理员账号改，免得把自己锁在外面。"

    /// `{"b": true}`, or a plain list.
    private static func ids(_ value: JSONValue?) -> Set<String> {
        if let object = value?.objectValue {
            return Set(object.filter { $0.value.boolValue != false }.keys)
        }
        if case .array(let items)? = value { return Set(items.compactMap(\.stringValue)) }
        return []
    }
}
