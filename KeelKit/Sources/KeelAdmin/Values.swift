import Foundation
import JMAP

/// The value Stalwart sends for a secret it will not show.
public let maskedSecret = "****"

// MARK: Stalwart's collection shapes

extension JSONValue {
    /// A `List<T>`, `{"0": a, "1": b}`, as an array in order. Also takes a
    /// plain array.
    public var listItems: [JSONValue] {
        switch self {
        case .array(let items): return items
        case .object(let object): return listKeys.compactMap { object[$0] }
        default: return []
        }
    }

    /// The keys of a `{"0": a, "2": b}` list, in order. Stalwart keeps an
    /// item's key when others are removed, and so does Keel: a patch can
    /// then say which item changed, and a masked secret stays with its own.
    public var listKeys: [String] {
        switch self {
        case .array(let items): return items.indices.map(String.init)
        case .object(let object): return object.keys.sorted { (Int($0) ?? .max, $0) < (Int($1) ?? .max, $1) }
        default: return []
        }
    }

    /// Without the items at these positions; the others keep their keys.
    public func removingListItems(atOffsets offsets: IndexSet) -> JSONValue {
        let keys = listKeys
        var object = listObject
        for offset in offsets where offset < keys.count { object[keys[offset]] = nil }
        return .object(object)
    }

    /// With one more item at the end, under the next free key.
    public func appendingListItem(_ item: JSONValue) -> JSONValue {
        var object = listObject
        let next = (listKeys.compactMap { Int($0) }.max() ?? -1) + 1
        object[String(next)] = item
        return .object(object)
    }

    private var listObject: [String: JSONValue] {
        switch self {
        case .array(let items):
            return Dictionary(uniqueKeysWithValues: items.enumerated().map { (String($0.offset), $0.element) })
        case .object(let object): return object
        default: return [:]
        }
    }

    /// An array back into the `{"0": a, "1": b}` shape.
    public static func list(_ items: [JSONValue]) -> JSONValue {
        .object(Dictionary(uniqueKeysWithValues: items.enumerated().map { (String($0.offset), $0.element) }))
    }

    /// A set, `{"a": true, "b": true}`, as its members in order.
    public var setMembers: [String] {
        switch self {
        case .object(let object): return object.filter { $0.value != .bool(false) }.keys.sorted()
        case .array(let items): return items.compactMap(\.stringValue)
        default: return []
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .int(let value): return Double(value)
        case .double(let value): return value
        default: return nil
        }
    }

    public var isNull: Bool { self == .null }

    /// `@type`, the variant of a nested object.
    public var typeName: String? { self["@type"]?.stringValue }
}

// MARK: Durations and sizes

/// A unit for durations (stored in milliseconds) or sizes (bytes).
public struct ValueUnit: Sendable, Hashable, Identifiable {
    public var label: String
    public var factor: Double
    public var id: String { label }

    public init(label: String, factor: Double) {
        self.label = label
        self.factor = factor
    }

    public static let durations: [ValueUnit] = [
        ValueUnit(label: "毫秒", factor: 1),
        ValueUnit(label: "秒", factor: 1000),
        ValueUnit(label: "分钟", factor: 60_000),
        ValueUnit(label: "小时", factor: 3_600_000),
        ValueUnit(label: "天", factor: 86_400_000),
    ]

    public static let sizes: [ValueUnit] = [
        ValueUnit(label: "字节", factor: 1),
        ValueUnit(label: "KB", factor: 1024),
        ValueUnit(label: "MB", factor: 1024 * 1024),
        ValueUnit(label: "GB", factor: 1024 * 1024 * 1024),
    ]

    /// The largest unit that shows `value` as a whole number.
    public static func best(for value: Double, in units: [ValueUnit]) -> ValueUnit {
        guard value != 0 else { return units.count > 1 ? units[1] : units[0] }
        return units.last { value.truncatingRemainder(dividingBy: $0.factor) == 0 } ?? units[0]
    }
}

public enum AdminFormat {
    /// Whole numbers without a decimal point; others in the shortest form
    /// that reads back as the same number, so editing never rounds.
    public static func number(_ value: Double) -> String {
        if value.rounded() == value, abs(value) < 1e15 { return String(Int(value)) }
        return String(value)
    }

    /// `90000` → `1.5 分钟`, `3600000` → `1 小时`.
    public static func duration(milliseconds value: Double) -> String {
        let unit = ValueUnit.durations.last { value >= $0.factor } ?? ValueUnit.durations[0]
        return "\(number((value / unit.factor * 100).rounded() / 100)) \(unit.label)"
    }

    public static func size(bytes value: Double) -> String {
        let unit = ValueUnit.sizes.last { value >= $0.factor } ?? ValueUnit.sizes[0]
        return "\(number((value / unit.factor * 100).rounded() / 100)) \(unit.label)"
    }

    public static func date(_ string: String) -> String {
        guard let date = JMAPCoding.parseDate(string) else { return string }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

// MARK: Showing a value

extension AdminSchema {
    /// A short text for a value, for list rows and read-only fields.
    /// Object ids come out as ids; screens that can look them up show names.
    public func summary(_ value: JSONValue?, type: FieldType) -> String {
        guard let value, !value.isNull else { return "—" }
        switch type {
        case .string(let format, _, _):
            guard let text = value.stringValue else { return "—" }
            switch format {
            case .secret, .secretText: return text.isEmpty ? "未设置" : "已设置"
            case .text, .html, .sieve:
                let first = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
                return first.isEmpty ? "—" : first
            default: return text.isEmpty ? "—" : text
            }
        case .number(let format, _, _, _):
            guard let number = value.doubleValue else { return "—" }
            switch format {
            case .duration: return AdminFormat.duration(milliseconds: number)
            case .size: return AdminFormat.size(bytes: number)
            default: return AdminFormat.number(number)
            }
        case .boolean:
            return value.boolValue == true ? "是" : "否"
        case .enumeration(let name, _):
            guard let raw = value.stringValue else { return "—" }
            return enumLabel(name, value: raw)
        case .object(let name, _):
            if let type = value.typeName { return variantLabel(of: name, type: type) ?? type }
            return "已设置"
        case .objectId:
            return value.stringValue ?? "—"
        case .objectList:
            let count = value.listItems.count
            return count == 0 ? "无" : "\(count) 项"
        case .set(let element, _, _):
            let members = value.setMembers
            if members.isEmpty { return "无" }
            let shown: [String]
            if case .enumeration(let name, _) = element {
                shown = members.map { enumLabel(name, value: $0) }
            } else {
                shown = members
            }
            return shown.count <= 3 ? shown.joined(separator: "、") : "\(shown.count) 项"
        case .map:
            let count = value.objectValue?.count ?? 0
            return count == 0 ? "无" : "\(count) 项"
        case .utcDateTime:
            return value.stringValue.map(AdminFormat.date) ?? "—"
        case .blobId:
            return value.stringValue == nil ? "—" : "文件"
        case .unknown:
            switch value {
            case .string(let text): return text
            case .int, .double: return AdminFormat.number(value.doubleValue ?? 0)
            case .bool(let flag): return flag ? "是" : "否"
            default: return "…"
            }
        }
    }

    /// An empty value of a type, for a new list item or map entry.
    public func emptyValue(_ type: FieldType) -> JSONValue {
        switch type {
        case .string(_, let nullable, _): return nullable ? .null : ""
        case .number(_, let nullable, let min, _): return nullable ? .null : .int(Int(min ?? 0))
        case .boolean: return false
        case .enumeration(let name, let nullable):
            return nullable ? .null : enumCases(name).first.map { .string($0.name) } ?? .null
        case .object(let name, let nullable):
            return nullable ? .null : newObject(name, type: nil)
        case .objectId: return .null
        case .objectList, .set, .map: return .object([:])
        case .utcDateTime(let nullable): return nullable ? .null : .string(JMAPCoding.formatDate(Date()))
        case .blobId, .unknown: return .null
        }
    }

    /// A nested object filled with its defaults; with variants, `@type` set.
    public func newObject(_ objectName: String, type: String?) -> JSONValue {
        var object: [String: JSONValue] = [:]
        let variants = schemas[objectName]?.variants ?? []
        let chosen = type ?? variants.first?.name
        if !variants.isEmpty, let chosen { object["@type"] = .string(chosen) }
        if let name = schemaName(of: objectName, type: chosen), let set = fields[name] {
            for (key, value) in set.defaults { object[key] = value }
        }
        return .object(object)
    }
}

// MARK: Editing

/// An item being edited: what the server sent and what is on screen. Only
/// changed top-level properties are sent back.
public struct AdminDraft: Sendable, Equatable {
    public var original: [String: JSONValue]
    public var current: JSONValue

    public init(_ original: [String: JSONValue]) {
        self.original = original
        self.current = .object(original)
    }

    public var isChanged: Bool { !patch.isEmpty }

    /// Properties that differ from the original, each replaced whole. A
    /// changed property that still holds a masked secret is sent as JSON
    /// pointer patches (`"dkim/selector": …`) for what changed inside it,
    /// so the secret the server keeps is not overwritten with `****`.
    public var patch: [String: JSONValue] {
        let now = current.objectValue ?? [:]
        var changes: [String: JSONValue] = [:]
        for key in Set(now.keys).union(original.keys) where key != "id" {
            let before = original[key] ?? .null
            let after = now[key] ?? .null
            guard before != after else { continue }
            if Self.containsMask(after) {
                Self.diff(before, after, path: Self.escape(key), into: &changes)
            } else {
                changes[key] = after
            }
        }
        return changes
    }

    static func diff(_ before: JSONValue, _ after: JSONValue, path: String, into changes: inout [String: JSONValue]) {
        guard before != after else { return }
        // A pointer to `@type` is ignored (v1.2.4): a changed variant goes
        // whole.
        if case .object(let old) = before, case .object(let new) = after, old["@type"] == new["@type"] {
            for key in Set(old.keys).union(new.keys) {
                diff(old[key] ?? .null, new[key] ?? .null, path: path + "/" + escape(key), into: &changes)
            }
        } else if after != .string(maskedSecret) {
            changes[path] = after
        }
    }

    /// JSON pointer escaping (RFC 6901).
    static func escape(_ key: String) -> String {
        key.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
    }

    /// Everything to send for a new item (no id, no masked secrets).
    public var creation: [String: JSONValue] {
        var value = current.objectValue ?? [:]
        value["id"] = nil
        return value.filter { !Self.containsMask($0.value) }
    }

    /// Whether a value holds a secret the server only shows as `****`.
    public static func containsMask(_ value: JSONValue) -> Bool {
        switch value {
        case .string(let text): return text == maskedSecret
        case .array(let items): return items.contains(where: containsMask)
        case .object(let object): return object.values.contains(where: containsMask)
        default: return false
        }
    }

    /// After `sent` was saved and the server's copy `fresh` read back:
    /// `fresh` becomes the starting point, and edits made since `sent` are
    /// kept on top of it. Stalwart numbers list items afresh after a save
    /// (`{"1": b, "2": c}` comes back as `{"0": b, "1": c}`), so those edits
    /// move to the new keys before the next patch points at them.
    public mutating func rebase(sent: JSONValue, onto fresh: [String: JSONValue]) {
        current = Self.carry(current, sent: sent, fresh: .object(fresh))
        original = fresh
    }

    /// `edited` with what did not change since `sent` taken from `fresh`.
    static func carry(_ edited: JSONValue, sent: JSONValue, fresh: JSONValue) -> JSONValue {
        if edited == sent { return fresh }
        guard case .object(let now) = edited, case .object(let before) = sent, case .object(let after) = fresh else {
            return edited
        }
        let renumbered = renumbering(before, after)
        var result: [String: JSONValue] = [:]
        // Items added since sending go after the renumbered ones.
        var next = after.count
        for key in now.keys.sorted(by: { (Int($0) ?? .max, $0) < (Int($1) ?? .max, $1) }) {
            let value = now[key]!
            let target: String
            if let renumbered {
                if let moved = renumbered[key] {
                    target = moved
                } else {
                    target = String(next)
                    next += 1
                }
            } else {
                target = key
            }
            if let old = before[key], let new = after[target] {
                result[target] = carry(value, sent: old, fresh: new)
            } else {
                result[target] = value
            }
        }
        return .object(result)
    }

    /// Old key → new key, when `after` is `before` as a list numbered
    /// again from 0; nil when it is not a renumbered list.
    static func renumbering(_ before: [String: JSONValue], _ after: [String: JSONValue]) -> [String: String]? {
        let old = before.keys.compactMap { Int($0) }.sorted()
        guard !old.isEmpty, old.count == before.count, after.count == before.count,
            Set(after.keys) == Set((0..<after.count).map(String.init)), old != Array(0..<old.count)
        else { return nil }
        return Dictionary(uniqueKeysWithValues: old.enumerated().map { (String($0.element), String($0.offset)) })
    }

    /// Takes what the server now has as the new starting point.
    public mutating func saved(_ item: [String: JSONValue]) {
        original = item
        current = .object(item)
    }
}
