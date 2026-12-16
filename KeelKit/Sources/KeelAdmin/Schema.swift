import Foundation
import JMAP

/// The description of Stalwart's admin that the server serves at
/// `/api/schema`: every object, its fields, how to show them as forms and
/// lists, and the navigation. The official WebUI is drawn from it, and so
/// are Keel's admin screens. See docs/ADMIN.md.
///
/// Decoding is lenient: a kind of object or field this version of Keel does
/// not know becomes `.unknown` instead of failing the whole schema.
public struct AdminSchema: Decodable, Sendable {
    public var objects: [String: SchemaObject]
    public var schemas: [String: ObjectSchema]
    public var fields: [String: FieldSet]
    public var forms: [String: Form]
    public var lists: [String: ListSpec]
    public var enums: [String: [EnumCase]]
    public var layouts: [Layout]
    /// Enterprise only; empty otherwise.
    public var dashboards: [Dashboard]

    public init(
        objects: [String: SchemaObject] = [:], schemas: [String: ObjectSchema] = [:],
        fields: [String: FieldSet] = [:], forms: [String: Form] = [:], lists: [String: ListSpec] = [:],
        enums: [String: [EnumCase]] = [:], layouts: [Layout] = [], dashboards: [Dashboard] = []
    ) {
        self.objects = objects
        self.schemas = schemas
        self.fields = fields
        self.forms = forms
        self.lists = lists
        self.enums = enums
        self.layouts = layouts
        self.dashboards = dashboards
    }

    private enum CodingKeys: String, CodingKey {
        case objects, schemas, fields, forms, lists, enums, layouts, dashboards
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        objects = try container.decodeIfPresent([String: SchemaObject].self, forKey: .objects) ?? [:]
        schemas = try container.decodeIfPresent([String: ObjectSchema].self, forKey: .schemas) ?? [:]
        fields = try container.decodeIfPresent([String: FieldSet].self, forKey: .fields) ?? [:]
        forms = try container.decodeIfPresent([String: Form].self, forKey: .forms) ?? [:]
        lists = try container.decodeIfPresent([String: ListSpec].self, forKey: .lists) ?? [:]
        enums = try container.decodeIfPresent([String: [EnumCase]].self, forKey: .enums) ?? [:]
        layouts = try container.decodeIfPresent([Layout].self, forKey: .layouts) ?? []
        // Dashboards are extra: one Keel can't read doesn't stop the admin.
        dashboards = (try? container.decodeIfPresent([Dashboard].self, forKey: .dashboards)) ?? []
    }

    public static func decode(_ data: Data) throws -> AdminSchema {
        try JSONDecoder().decode(AdminSchema.self, from: data)
    }
}

// MARK: Objects

public struct SchemaObject: Decodable, Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        /// A collection: a list and a form for each item.
        case object
        /// One instance, id `singleton`: just a form.
        case singleton
        /// Part of another object (`objectName`): a list with fixed filters,
        /// or some of a singleton's fields.
        case view
        case unknown
    }

    public var kind: Kind
    public var description: String?
    /// Add `Get`, `Query`, `Create`, `Update` or `Destroy` for the permission.
    public var permissionPrefix: String?
    /// For a view, the object it shows.
    public var objectName: String?
    /// Only on Stalwart's enterprise edition.
    public var enterprise: Bool

    public init(
        kind: Kind, description: String? = nil, permissionPrefix: String? = nil, objectName: String? = nil,
        enterprise: Bool = false
    ) {
        self.kind = kind
        self.description = description
        self.permissionPrefix = permissionPrefix
        self.objectName = objectName
        self.enterprise = enterprise
    }

    private enum CodingKeys: String, CodingKey {
        case type, description, permissionPrefix, objectName, enterprise
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = Kind(rawValue: try container.decodeIfPresent(String.self, forKey: .type) ?? "") ?? .unknown
        description = try container.decodeIfPresent(String.self, forKey: .description)
        permissionPrefix = try container.decodeIfPresent(String.self, forKey: .permissionPrefix)
        objectName = try container.decodeIfPresent(String.self, forKey: .objectName)
        enterprise = try container.decodeIfPresent(Bool.self, forKey: .enterprise) ?? false
    }
}

/// Which fields an object has: one set, or one per variant (`@type`).
public enum ObjectSchema: Decodable, Sendable, Equatable {
    case single(schemaName: String)
    case multiple(variants: [Variant])

    public struct Variant: Decodable, Sendable, Hashable, Identifiable {
        /// The `@type` value.
        public var name: String
        public var label: String
        /// Its fields; nil when the variant has none.
        public var schemaName: String?

        public var id: String { name }

        public init(name: String, label: String, schemaName: String? = nil) {
            self.name = name
            self.label = label
            self.schemaName = schemaName
        }
    }

    private enum CodingKeys: String, CodingKey {
        case type, schemaName, variants
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let variants = try container.decodeIfPresent([Variant].self, forKey: .variants) {
            self = .multiple(variants: variants)
        } else {
            self = .single(schemaName: try container.decode(String.self, forKey: .schemaName))
        }
    }

    public var variants: [Variant] {
        if case .multiple(let variants) = self { return variants }
        return []
    }
}

// MARK: Fields

public struct FieldSet: Decodable, Sendable {
    public var properties: [String: Field]
    /// Values a new object starts with.
    public var defaults: [String: JSONValue]

    public init(properties: [String: Field], defaults: [String: JSONValue] = [:]) {
        self.properties = properties
        self.defaults = defaults
    }

    private enum CodingKeys: String, CodingKey { case properties, defaults }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        properties = try container.decodeIfPresent([String: Field].self, forKey: .properties) ?? [:]
        defaults = try container.decodeIfPresent([String: JSONValue].self, forKey: .defaults) ?? [:]
    }
}

public struct Field: Decodable, Sendable, Equatable {
    public enum Update: String, Sendable, Equatable {
        case mutable
        /// Set when the object is made, never after.
        case immutable
        /// Only the server sets it.
        case serverSet
    }

    public var description: String?
    public var type: FieldType
    public var update: Update
    public var enterprise: Bool

    public init(type: FieldType, update: Update = .mutable, description: String? = nil, enterprise: Bool = false) {
        self.type = type
        self.update = update
        self.description = description
        self.enterprise = enterprise
    }

    private enum CodingKeys: String, CodingKey { case description, type, update, enterprise }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        type = try container.decode(FieldType.self, forKey: .type)
        update = Update(rawValue: try container.decodeIfPresent(String.self, forKey: .update) ?? "") ?? .mutable
        enterprise = try container.decodeIfPresent(Bool.self, forKey: .enterprise) ?? false
    }

    /// Whether Keel may change it: on a new object anything but server-set
    /// fields, afterwards only mutable ones.
    public func isEditable(creating: Bool) -> Bool {
        switch update {
        case .mutable: return true
        case .immutable: return creating
        case .serverSet: return false
        }
    }
}

public enum StringFormat: String, Sendable, Equatable {
    case string, uri, emailAddress, ipAddress, ipNetwork, socketAddress, localTime
    /// Several lines.
    case text, html, sieve
    /// Read back as `****`.
    case secret, secretText
    case color, image
    case unknown
}

public enum NumberFormat: String, Sendable, Equatable {
    case integer, unsignedInteger, float
    /// Milliseconds.
    case duration
    /// Bytes.
    case size
    case unknown
}

public indirect enum FieldType: Sendable, Equatable {
    case string(format: StringFormat, nullable: Bool, maxLength: Int?)
    case number(format: NumberFormat, nullable: Bool, min: Double?, max: Double?)
    case boolean
    case enumeration(name: String, nullable: Bool)
    /// A nested object (see `AdminSchema.schemas`).
    case object(name: String, nullable: Bool)
    /// The id of another object, or of an item of a view.
    case objectId(name: String, nullable: Bool)
    /// `{"0": {…}, "1": {…}}`
    case objectList(name: String, minItems: Int?, maxItems: Int?)
    /// `{"value": true, …}`
    case set(element: FieldType, minItems: Int?, maxItems: Int?)
    case map(key: FieldType, value: FieldType, maxItems: Int?)
    case utcDateTime(nullable: Bool)
    case blobId(format: String?)
    case unknown(String)

    public var isNullable: Bool {
        switch self {
        case .string(_, let nullable, _), .number(_, let nullable, _, _), .enumeration(_, let nullable),
            .object(_, let nullable), .objectId(_, let nullable), .utcDateTime(let nullable):
            return nullable
        default:
            return false
        }
    }
}

extension FieldType: Decodable {
    private enum CodingKeys: String, CodingKey {
        case type, format, nullable, maxLength, min, max, enumName, objectName, minItems, maxItems
        case elementClass = "class"
        case keyClass, valueClass
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decodeIfPresent(String.self, forKey: .type) ?? ""
        let nullable = try container.decodeIfPresent(Bool.self, forKey: .nullable) ?? false
        func string(_ key: CodingKeys) throws -> String { try container.decodeIfPresent(String.self, forKey: key) ?? "" }
        func int(_ key: CodingKeys) throws -> Int? { try container.decodeIfPresent(Int.self, forKey: key) }
        func double(_ key: CodingKeys) throws -> Double? { try container.decodeIfPresent(Double.self, forKey: key) }
        switch type {
        case "string":
            self = .string(
                format: StringFormat(rawValue: try string(.format)) ?? .unknown, nullable: nullable,
                maxLength: try int(.maxLength))
        case "number":
            self = .number(
                format: NumberFormat(rawValue: try string(.format)) ?? .unknown, nullable: nullable,
                min: try double(.min), max: try double(.max))
        case "boolean":
            self = .boolean
        case "enum":
            self = .enumeration(name: try string(.enumName), nullable: nullable)
        case "object":
            self = .object(name: try string(.objectName), nullable: nullable)
        case "objectId":
            self = .objectId(name: try string(.objectName), nullable: nullable)
        case "objectList":
            self = .objectList(name: try string(.objectName), minItems: try int(.minItems), maxItems: try int(.maxItems))
        case "set":
            self = .set(
                element: try container.decode(FieldType.self, forKey: .elementClass), minItems: try int(.minItems),
                maxItems: try int(.maxItems))
        case "map":
            self = .map(
                key: try container.decode(FieldType.self, forKey: .keyClass),
                value: try container.decode(FieldType.self, forKey: .valueClass), maxItems: try int(.maxItems))
        case "utcDateTime":
            self = .utcDateTime(nullable: nullable)
        case "blobId":
            self = .blobId(format: try container.decodeIfPresent(String.self, forKey: .format))
        default:
            self = .unknown(type)
        }
    }
}

// MARK: Forms and lists

public struct Form: Decodable, Sendable {
    public var title: String?
    public var subtitle: String?
    public var sections: [Section]

    public struct Section: Decodable, Sendable, Identifiable {
        public var title: String?
        public var fields: [FormField]
        public var id: String { (title ?? "") + fields.map(\.name).joined(separator: ",") }

        public init(title: String?, fields: [FormField]) {
            self.title = title
            self.fields = fields
        }
    }

    public init(title: String? = nil, subtitle: String? = nil, sections: [Section]) {
        self.title = title
        self.subtitle = subtitle
        self.sections = sections
    }

    private enum CodingKeys: String, CodingKey { case title, subtitle, sections }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        subtitle = try container.decodeIfPresent(String.self, forKey: .subtitle)
        sections = try container.decodeIfPresent([Section].self, forKey: .sections) ?? []
    }
}

public struct FormField: Decodable, Sendable, Identifiable, Equatable {
    public var name: String
    public var label: String
    public var placeholder: String?
    /// For maps: what the keys and values are.
    public var keyLabel: String?
    public var valueLabel: String?

    public var id: String { name }

    public init(name: String, label: String, placeholder: String? = nil, keyLabel: String? = nil, valueLabel: String? = nil) {
        self.name = name
        self.label = label
        self.placeholder = placeholder
        self.keyLabel = keyLabel
        self.valueLabel = valueLabel
    }
}

extension ListSpec {
    /// The filter a search box fills in: `text` where the list has it,
    /// otherwise its first text filter (`name`, `address`, `description`…).
    public var searchField: String? {
        let texts = filters.filter { $0.kind == .text }
        return texts.first { $0.field == "text" }?.field ?? texts.first?.field
    }
}

public struct ListSpec: Decodable, Sendable {
    public var title: String
    public var subtitle: String?
    public var singularName: String?
    public var pluralName: String?
    /// The property that names an item.
    public var labelProperty: String?
    public var columns: [Column]
    public var filters: [Filter]
    /// Always part of the query, and of a new item.
    public var filtersStatic: [String: JSONValue]
    /// Per item, besides opening it.
    public var itemActions: [ItemAction]
    /// On everything the list shows.
    public var massActions: [ItemAction]

    public struct Column: Decodable, Sendable, Equatable {
        public var name: String
        public var label: String
    }

    public init(
        title: String, subtitle: String? = nil, singularName: String? = nil, pluralName: String? = nil,
        labelProperty: String? = nil, columns: [Column] = [], filters: [Filter] = [],
        filtersStatic: [String: JSONValue] = [:], itemActions: [ItemAction] = [], massActions: [ItemAction] = []
    ) {
        self.title = title
        self.subtitle = subtitle
        self.singularName = singularName
        self.pluralName = pluralName
        self.labelProperty = labelProperty
        self.columns = columns
        self.filters = filters
        self.filtersStatic = filtersStatic
        self.itemActions = itemActions
        self.massActions = massActions
    }

    private enum CodingKeys: String, CodingKey {
        case title, subtitle, singularName, pluralName, labelProperty, columns, filters, filtersStatic, itemActions,
            massActions
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        subtitle = try container.decodeIfPresent(String.self, forKey: .subtitle)
        singularName = try container.decodeIfPresent(String.self, forKey: .singularName)
        pluralName = try container.decodeIfPresent(String.self, forKey: .pluralName)
        labelProperty = try container.decodeIfPresent(String.self, forKey: .labelProperty)
        columns = try container.decodeIfPresent([Column].self, forKey: .columns) ?? []
        filters = try container.decodeIfPresent([Filter].self, forKey: .filters) ?? []
        filtersStatic = try container.decodeIfPresent([String: JSONValue].self, forKey: .filtersStatic) ?? [:]
        itemActions = try container.decodeIfPresent([ItemAction].self, forKey: .itemActions) ?? []
        massActions = try container.decodeIfPresent([ItemAction].self, forKey: .massActions) ?? []
    }
}

public struct Filter: Decodable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Sendable, Equatable {
        case text, objectId, date, integer
        case enumeration = "enum"
        case unknown
    }

    public var kind: Kind
    /// The filter's key in `x:<Object>/query`.
    public var field: String
    public var label: String
    public var objectName: String?
    public var enumName: String?

    public var id: String { field }

    private enum CodingKeys: String, CodingKey { case type, field, label, objectName, enumName }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = Kind(rawValue: try container.decodeIfPresent(String.self, forKey: .type) ?? "") ?? .unknown
        field = try container.decodeIfPresent(String.self, forKey: .field) ?? ""
        label = try container.decodeIfPresent(String.self, forKey: .label) ?? field
        objectName = try container.decodeIfPresent(String.self, forKey: .objectName)
        enumName = try container.decodeIfPresent(String.self, forKey: .enumName)
    }
}

public struct ItemAction: Decodable, Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        /// Open the item through another view (another form of it).
        case view
        /// List another object filtered by this item: `fieldName` = its id.
        case query
        /// Set `properties` on the item.
        case setProperty
        case delete
        case separator
        case unknown
    }

    public var kind: Kind
    public var label: String
    public var objectName: String?
    public var fieldName: String?
    public var properties: [String: JSONValue]

    public init(
        kind: Kind, label: String = "", objectName: String? = nil, fieldName: String? = nil,
        properties: [String: JSONValue] = [:]
    ) {
        self.kind = kind
        self.label = label
        self.objectName = objectName
        self.fieldName = fieldName
        self.properties = properties
    }

    private enum CodingKeys: String, CodingKey { case type, label, objectName, fieldName, properties }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = Kind(rawValue: try container.decodeIfPresent(String.self, forKey: .type) ?? "") ?? .unknown
        label = try container.decodeIfPresent(String.self, forKey: .label) ?? ""
        objectName = try container.decodeIfPresent(String.self, forKey: .objectName)
        fieldName = try container.decodeIfPresent(String.self, forKey: .fieldName)
        properties = try container.decodeIfPresent([String: JSONValue].self, forKey: .properties) ?? [:]
    }
}

public struct EnumCase: Decodable, Sendable, Equatable, Identifiable {
    public var name: String
    public var label: String
    public var explanation: String?

    public var id: String { name }

    public init(name: String, label: String, explanation: String? = nil) {
        self.name = name
        self.label = label
        self.explanation = explanation
    }

    private enum CodingKeys: String, CodingKey { case name, label, explanation }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        label = try container.decodeIfPresent(String.self, forKey: .label) ?? name
        explanation = try container.decodeIfPresent(String.self, forKey: .explanation)
    }
}

// MARK: Navigation

/// One of the three trees: Management, Settings, Account.
public struct Layout: Decodable, Sendable {
    public var name: String
    public var icon: String?
    public var items: [LayoutItem]

    public init(name: String, icon: String? = nil, items: [LayoutItem]) {
        self.name = name
        self.icon = icon
        self.items = items
    }
}

public indirect enum LayoutItem: Decodable, Sendable, Equatable {
    /// `viewName` is an object (`x:Domain`), a view (`x:Account/User`), a
    /// standard JMAP object (`VacationResponse`) or `CustomComponent/…`.
    case link(name: String, icon: String?, viewName: String)
    case container(name: String, icon: String?, items: [LayoutItem])

    private enum CodingKeys: String, CodingKey { case link, container, type, name, icon, viewName, items }

    private struct Link: Decodable {
        var name: String
        var icon: String?
        var viewName: String
    }

    private struct Container: Decodable {
        var name: String
        var icon: String?
        var items: [LayoutItem]
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // The top level wraps items as {"link": {…}} or {"container": {…}};
        // nested ones say {"type": "link", …}.
        if let link = try container.decodeIfPresent(Link.self, forKey: .link) {
            self = .link(name: link.name, icon: link.icon, viewName: link.viewName)
        } else if let group = try container.decodeIfPresent(Container.self, forKey: .container) {
            self = .container(name: group.name, icon: group.icon, items: group.items)
        } else if try container.decodeIfPresent(String.self, forKey: .type) == "container" {
            self = .container(
                name: try container.decode(String.self, forKey: .name),
                icon: try container.decodeIfPresent(String.self, forKey: .icon),
                items: try container.decodeIfPresent([LayoutItem].self, forKey: .items) ?? [])
        } else {
            self = .link(
                name: try container.decode(String.self, forKey: .name),
                icon: try container.decodeIfPresent(String.self, forKey: .icon),
                viewName: try container.decode(String.self, forKey: .viewName))
        }
    }

    public var name: String {
        switch self {
        case .link(let name, _, _), .container(let name, _, _): return name
        }
    }

    public var isLink: Bool {
        if case .link = self { return true }
        return false
    }
}
