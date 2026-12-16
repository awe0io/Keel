import Foundation
import JMAP

/// What the signed-in account may do, from `/api/account`.
public struct AdminAccountInfo: Decodable, Sendable, Equatable {
    public var permissions: Set<String>
    /// `community` or `enterprise`.
    public var edition: String
    public var locale: String?

    public init(permissions: Set<String>, edition: String = "community", locale: String? = nil) {
        self.permissions = permissions
        self.edition = edition
        self.locale = locale
    }

    private enum CodingKeys: String, CodingKey { case permissions, edition, locale }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        permissions = Set(try container.decodeIfPresent([String].self, forKey: .permissions) ?? [])
        edition = try container.decodeIfPresent(String.self, forKey: .edition) ?? "community"
        locale = try container.decodeIfPresent(String.self, forKey: .locale)
    }

    public var isEnterprise: Bool { edition != "community" }
}

public enum AdminOperation: String, Sendable, CaseIterable {
    case get = "Get"
    case query = "Query"
    case create = "Create"
    case update = "Update"
    case destroy = "Destroy"
}

/// A link's target with everything needed to show it.
public struct ResolvedView: Sendable {
    /// What the link names: `x:Account/User`.
    public var viewName: String
    /// The object behind it: `x:Account`.
    public var objectName: String
    /// The object's kind (a view resolves to its object's).
    public var kind: SchemaObject.Kind
    public var permissionPrefix: String
    public var enterprise: Bool
    public var description: String?
}

/// A form to draw: the sections and the fields they refer to.
public struct ResolvedForm: Sendable {
    public var title: String?
    public var subtitle: String?
    public var sections: [Form.Section]
    public var fields: FieldSet
}

extension AdminSchema {
    /// Follows a view to its object. Nil for names that are not management
    /// objects (standard JMAP objects, custom components) or unknown ones.
    public func resolve(_ viewName: String) -> ResolvedView? {
        guard let entry = objects[viewName] else { return nil }
        if entry.kind == .view {
            guard let parentName = entry.objectName, let parent = objects[parentName], parent.kind != .view,
                let prefix = parent.permissionPrefix
            else { return nil }
            return ResolvedView(
                viewName: viewName, objectName: parentName, kind: parent.kind, permissionPrefix: prefix,
                enterprise: parent.enterprise || entry.enterprise, description: parent.description)
        }
        guard let prefix = entry.permissionPrefix else { return nil }
        return ResolvedView(
            viewName: viewName, objectName: viewName, kind: entry.kind, permissionPrefix: prefix,
            enterprise: entry.enterprise, description: entry.description)
    }

    /// The list spec for a view: its own, or its object's.
    public func list(for viewName: String) -> ListSpec? {
        if let list = lists[viewName] { return list }
        if let objectName = objects[viewName]?.objectName { return lists[objectName] }
        return nil
    }

    /// The list for choosing or naming `viewName` items: its own, or else
    /// one of its object's views (`x:Account` has none of its own, only
    /// User, Group and Resource), without that view's fixed filter so every
    /// item shows.
    public func pickerList(for viewName: String) -> ListSpec? {
        if let list = list(for: viewName) { return list }
        let objectName = objects[viewName]?.objectName ?? viewName
        let views = objects.filter { $0.value.objectName == objectName }.keys.sorted()
        guard var list = views.lazy.compactMap({ lists[$0] }).first else { return nil }
        list.filtersStatic = [:]
        return list
    }

    /// The variants of an object, if it has several. With fixed filters
    /// (`{"@type": "User"}`) only the matching one.
    public func variants(of objectName: String, fixed: [String: JSONValue] = [:]) -> [ObjectSchema.Variant] {
        let all = schemas[objectName]?.variants ?? []
        if let type = fixed["@type"]?.stringValue { return all.filter { $0.name == type } }
        return all
    }

    /// The field set name for an object and, if it has variants, the
    /// variant named by `@type`.
    public func schemaName(of objectName: String, type: String?) -> String? {
        switch schemas[objectName] {
        case .single(let name):
            return name
        case .multiple(let variants):
            let variant = variants.first { $0.name == type } ?? (type == nil ? variants.first : nil)
            return variant?.schemaName
        case nil:
            return fields[objectName] != nil ? objectName : nil
        }
    }

    /// The form for a view (or a nested object) whose value has this
    /// `@type`. Falls back to every field in name order when the schema has
    /// no form for it.
    public func form(for viewName: String, objectName: String? = nil, type: String?) -> ResolvedForm? {
        let objectName = objectName ?? objects[viewName]?.objectName ?? viewName
        let schemaName = self.schemaName(of: objectName, type: type)
        let fieldSet = schemaName.flatMap { fields[$0] } ?? FieldSet(properties: [:])
        // A view's own form wins (it shows part of the object); then the
        // variant's, then the object's.
        let form: Form? =
            (viewName != objectName ? forms[viewName] : nil)
            ?? schemaName.flatMap { forms[$0] }
            ?? forms[objectName]
        if let form {
            let sections = form.sections.map { section in
                Form.Section(
                    title: section.title, fields: section.fields.filter { fieldSet.properties[$0.name] != nil })
            }
            .filter { !$0.fields.isEmpty }
            return ResolvedForm(title: form.title, subtitle: form.subtitle, sections: sections, fields: fieldSet)
        }
        guard schemaName != nil else {
            return ResolvedForm(title: nil, subtitle: nil, sections: [], fields: fieldSet)
        }
        let names = fieldSet.properties.keys.filter { $0 != "id" && $0 != "@type" }.sorted()
        let section = Form.Section(title: nil, fields: names.map { FormField(name: $0, label: $0) })
        return ResolvedForm(title: nil, subtitle: nil, sections: names.isEmpty ? [] : [section], fields: fieldSet)
    }

    public func enumCases(_ name: String) -> [EnumCase] { enums[name] ?? [] }

    public func enumLabel(_ name: String, value: String) -> String {
        enums[name]?.first { $0.name == value }?.label ?? value
    }

    /// The label of an object's variant, for `{"@type": "Manual"}`.
    public func variantLabel(of objectName: String, type: String) -> String? {
        schemas[objectName]?.variants.first { $0.name == type }?.label
    }
}

// MARK: Permissions

/// Decides what an account sees and may do, the way the official WebUI does.
public struct AdminAccess: Sendable {
    public let schema: AdminSchema
    public let account: AdminAccountInfo

    /// The account's own credentials; the admin trees do not show them for
    /// other accounts.
    public static let personalOnly: Set<String> = [
        "x:AccountPassword", "x:AccountSettings", "x:ApiKey", "x:AppPassword", "x:OAuthGrant", "x:Passkey",
    ]

    /// Settings that can cut clients, Keel included, off from the server:
    /// listeners and network, HTTP, JMAP limits, TLS certificates, sign-in,
    /// where the data lives, clustering and automatic IP bans. A wrong value
    /// there has to be fixed from somewhere that can still connect, so Keel
    /// leaves them to the web admin. The block and allow lists stay, so a
    /// banned address can be let back in from the phone.
    public static let webOnly: Set<String> = [
        "x:SystemSettings", "x:SystemSettings/NetworkSettings", "x:NetworkListener", "x:SystemSettings/NetworkServices",
        "x:Http", "x:Http/HttpSecurity",
        "x:Jmap", "x:Jmap/JmapLimits", "x:Jmap/JmapPush", "x:Jmap/JmapWebsocket",
        "x:DataStore", "x:BlobStore", "x:InMemoryStore",
        "x:Authentication", "x:Directory", "x:OidcProvider",
        "x:Certificate", "x:AcmeProvider",
        "x:Coordinator", "x:ClusterRole",
        "x:Security",
    ]

    /// Every permission the server defines.
    private let defined: Set<String>

    public init(schema: AdminSchema, account: AdminAccountInfo) {
        self.schema = schema
        self.account = account
        defined = Set(schema.enumCases("Permission").map(\.name))
    }

    public func can(_ operation: AdminOperation, _ view: ResolvedView) -> Bool {
        if view.kind == .singleton, operation == .create || operation == .destroy { return false }
        if view.enterprise && !account.isEnterprise { return false }
        return account.permissions.contains(view.permissionPrefix + operation.rawValue)
    }

    /// Objects that can only be made, such as actions (`sysActionCreate`
    /// exists, `sysActionGet` does not).
    public func isCreateOnly(_ view: ResolvedView) -> Bool {
        return defined.contains(view.permissionPrefix + "Create") && !defined.contains(view.permissionPrefix + "Get")
    }

    /// Stalwart's delivery test (`/api/live/delivery`), a page of its own.
    public static let deliveryTest = "CustomComponent/LiveDelivery"
    /// The dashboards (enterprise): stored metrics and live ones.
    public static let dashboard = "CustomComponent/Dashboard"
    /// Live tracing (enterprise, `/api/live/tracing`).
    public static let liveTracing = "CustomComponent/LiveTracing"

    /// Whether the account may read stored metrics.
    public var readsMetricHistory: Bool {
        account.isEnterprise && account.permissions.isSuperset(of: ["sysMetricQuery", "sysMetricGet"])
    }

    /// Whether the account may follow metrics live.
    public var readsLiveMetrics: Bool {
        account.isEnterprise && account.permissions.contains("liveMetrics")
    }

    /// Whether a link shows up, in the navigation or from a list's menu
    /// ("view", "query"). Keel draws management objects the account
    /// may read, except the `webOnly` ones; standard JMAP objects and custom
    /// components only if Keel has a screen for them (`native`).
    public func isVisible(_ viewName: String, native: Set<String> = []) -> Bool {
        if Self.webOnly.contains(viewName) { return false }
        if viewName == Self.deliveryTest {
            return native.contains(viewName) && account.permissions.contains("liveDeliveryTest")
        }
        if viewName == Self.dashboard {
            return native.contains(viewName) && !schema.dashboards.isEmpty && (readsMetricHistory || readsLiveMetrics)
        }
        if viewName == Self.liveTracing {
            return native.contains(viewName) && account.isEnterprise && account.permissions.contains("liveTracing")
        }
        // The account's own auto-reply, a JMAP object with permissions of
        // its own (#73). A server that does not define them leaves it open.
        if viewName == "VacationResponse", defined.contains("jmapVacationResponseGet") {
            return native.contains(viewName) && account.permissions.contains("jmapVacationResponseGet")
        }
        // Standard JMAP objects (Mailbox, Calendar, SieveScript…) use their
        // own capabilities and methods; only Keel's own screens show them.
        guard viewName.hasPrefix("x:"), let view = schema.resolve(viewName) else {
            return native.contains(viewName)
        }
        // Any view of a web-only object, not just the names listed: a link
        // from a list's menu may name another view of it (#73).
        if Self.webOnly.contains(view.objectName) { return false }
        if view.enterprise && !account.isEnterprise { return false }
        if isCreateOnly(view) { return can(.create, view) }
        return can(.get, view)
    }

    /// The trees with only what this account can open; empty groups go.
    public func navigation(native: Set<String> = []) -> [Layout] {
        schema.layouts.compactMap { layout in
            let items = filter(layout.items, native: native)
            return items.isEmpty ? nil : Layout(name: layout.name, icon: layout.icon, items: items)
        }
    }

    private func filter(_ items: [LayoutItem], native: Set<String>) -> [LayoutItem] {
        items.compactMap { item in
            switch item {
            case .link(_, _, let viewName):
                return isVisible(viewName, native: native) ? item : nil
            case .container(let name, let icon, let children):
                let kept = filter(children, native: native)
                return kept.isEmpty ? nil : .container(name: name, icon: icon, items: kept)
            }
        }
    }

    /// Whether a field shows on this edition.
    public func shows(_ field: Field) -> Bool {
        !field.enterprise || account.isEnterprise
    }
}
