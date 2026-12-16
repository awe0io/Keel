import JMAP
import KeelAdmin
import SwiftUI

/// A filter in use: what it asks the server for, and how its chip reads.
struct ChosenFilter: Equatable {
    var choice: FilterChoice
    var label: String
}

/// The list's non-text filters as a row of chips under the search field:
/// a menu each (an object to pick from opens the picker), and a chip to
/// clear them once any is on.
struct AdminFilterBar: View {
    let model: AdminModel
    let filters: [Filter]
    @Binding var chosen: [String: ChosenFilter]
    /// An object filter's picker is wanted.
    let pick: (Filter) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            GlassGroup(spacing: 8) {
                HStack(spacing: 8) {
                    if !chosen.isEmpty {
                        Button {
                            Feedback.selection()
                            chosen = [:]
                        } label: {
                            Label("清除", systemImage: "xmark")
                                .labelStyle(.iconOnly)
                                .font(.subheadline.weight(.medium))
                                .frame(width: 36, height: 36)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .chipGlass()
                        .accessibilityLabel("清除筛选")
                    }
                    ForEach(filters) { filter in
                        chip(filter)
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .scrollClipDisabled()
    }

    @ViewBuilder
    private func chip(_ filter: Filter) -> some View {
        let current = chosen[filter.field]
        let text = current.map { String(localized: "\(filter.label)：\($0.label)") } ?? filter.label
        if filter.kind == .objectId {
            Button {
                pick(filter)
            } label: {
                ChipLabel(text: text, selected: current != nil)
            }
            .buttonStyle(.plain)
            .chipGlass()
        } else {
            Menu {
                Button {
                    choose(nil, for: filter)
                } label: {
                    if current == nil { Label("全部", systemImage: "checkmark") } else { Text("全部") }
                }
                ForEach(options(for: filter), id: \.label) { option in
                    Button {
                        choose(ChosenFilter(choice: option.choice, label: option.label), for: filter)
                    } label: {
                        if current?.label == option.label {
                            Label(option.label, systemImage: "checkmark")
                        } else {
                            Text(option.label)
                        }
                    }
                }
            } label: {
                ChipLabel(text: text, selected: current != nil)
            }
            .buttonStyle(.plain)
            .chipGlass()
        }
    }

    private func choose(_ choice: ChosenFilter?, for filter: Filter) {
        Feedback.selection()
        chosen[filter.field] = choice
    }

    private func options(for filter: Filter) -> [(label: String, choice: FilterChoice)] {
        switch filter.kind {
        case .enumeration:
            return (model.schema?.enumCases(filter.enumName ?? "") ?? []).map { ($0.label, .equals($0.name)) }
        case .date:
            return FilterChoice.datePresets(for: filter.field)
        case .integer:
            return FilterChoice.numberPresets
        default:
            return []
        }
    }
}

private struct ChipLabel: View {
    let text: String
    let selected: Bool

    var body: some View {
        HStack(spacing: 4) {
            // Shortened by hand: in a sideways scroll a width limit would
            // not truncate it.
            Text(text.count > 24 ? String(text.prefix(23)) + "…" : text)
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.caption2.weight(.semibold))
                .accessibilityHidden(true)
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(selected ? Color.white : Color.primary)
        .padding(.horizontal, 14)
        .frame(height: 36)
        .background {
            if selected { Capsule().fill(Color.accentColor) }
        }
        .contentShape(Capsule())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension AdminFilterBar {
    /// The filters a list offers as chips: not text (that is the search),
    /// not one the list is already held to, and for objects only those the
    /// account may list (the edition's too: tenants are enterprise only).
    static func usable(_ list: ListSpec?, fixed: [String: JSONValue], model: AdminModel) -> [Filter] {
        guard let list, let schema = model.schema, let access = model.access else { return [] }
        return list.menuFilters.filter { filter in
            guard fixed[filter.field] == nil else { return false }
            switch filter.kind {
            case .objectId:
                guard let target = filter.objectName, let view = schema.resolve(target) else { return false }
                return access.can(.query, view) && access.can(.get, view)
            case .enumeration:
                return !schema.enumCases(filter.enumName ?? "").isEmpty
            default:
                return true
            }
        }
    }
}
