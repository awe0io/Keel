import Foundation
import JMAP

/// A choice in one of a list's non-text filters (`ListSpec.filters`), and
/// the query conditions it stands for. Written the way Stalwart's web
/// admin writes them: an enum or id as is; a date or number with an
/// `IsGreaterThan…` / `IsLessThan…` suffix on the field.
public enum FilterChoice: Sendable, Hashable {
    /// An enum value or an object id.
    case equals(String)
    /// Dates after and / or before.
    case between(after: Date?, before: Date?)
    case moreThanZero
    case zero

    public func conditions(_ field: String) -> [String: JSONValue] {
        switch self {
        case .equals(let value):
            return [field: .string(value)]
        case .between(let after, let before):
            var conditions: [String: JSONValue] = [:]
            if let after { conditions[field + "IsGreaterThanOrEqual"] = .string(JMAPCoding.formatDate(after)) }
            if let before { conditions[field + "IsLessThan"] = .string(JMAPCoding.formatDate(before)) }
            return conditions
        case .moreThanZero:
            return [field + "IsGreaterThan": .int(0)]
        case .zero:
            return [field: .int(0)]
        }
    }

    /// The date choices that make sense for a field: ahead for when
    /// something ends (`expiresAt`, `due`), back for when it happened.
    public static func datePresets(for field: String, now: Date = Date()) -> [(label: String, choice: FilterChoice)] {
        let hour: TimeInterval = 3600
        let day = 24 * hour
        if field == "expiresAt" || field == "due" {
            return [
                (String(localized: "已到期"), .between(after: nil, before: now)),
                (String(localized: "24 小时内到期"), .between(after: now, before: now + day)),
                (String(localized: "7 天内到期"), .between(after: now, before: now + 7 * day)),
                (String(localized: "还没到期"), .between(after: now, before: nil)),
            ]
        }
        return [
            (String(localized: "过去 1 小时"), .between(after: now - hour, before: nil)),
            (String(localized: "过去 24 小时"), .between(after: now - day, before: nil)),
            (String(localized: "过去 7 天"), .between(after: now - 7 * day, before: nil)),
            (String(localized: "过去 30 天"), .between(after: now - 30 * day, before: nil)),
        ]
    }

    public static let numberPresets: [(label: String, choice: FilterChoice)] = [
        (String(localized: "大于 0"), .moreThanZero), (String(localized: "等于 0"), .zero),
    ]
}

extension ListSpec {
    /// The filters shown as menus: every kind but text (that one is the
    /// search field) that Keel knows how to offer.
    public var menuFilters: [Filter] {
        filters.filter { [.enumeration, .objectId, .date, .integer].contains($0.kind) }
    }
}
