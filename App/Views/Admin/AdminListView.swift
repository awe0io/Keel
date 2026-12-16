import JMAP
import KeelAdmin
import SwiftUI

/// Where a row's menu leads.
enum AdminDestination: Hashable, Identifiable {
    /// One item through a view (another form of it).
    case item(viewName: String, id: String, title: String)
    /// Another object's list, filtered by this item.
    case list(viewName: String, filter: [String: JSONValue], title: String)

    var id: Self { self }
}

/// The items of an object or view: search, pages of 50, open, delete,
/// add, and the list's own actions.
struct AdminListView: View {
    let model: AdminModel
    let viewName: String
    let title: String
    /// Extra conditions, from another item's menu ("Members").
    var filter: [String: JSONValue] = [:]

    @State private var ids: [String] = []
    @State private var items: [String: JSONValue] = [:]
    @State private var total: Int?
    /// Where the next page starts on the server: past every row read, even
    /// ones already shown (a list that moved), so "more" always moves on.
    @State private var nextPosition = 0
    @State private var loaded = false
    @State private var isLoading = false
    @State private var error: String?
    @State private var search = ""
    @State private var creating = false
    @State private var deleting: String?
    @State private var massAction: ItemAction?
    /// A mass action under way: not started again until it is done.
    @State private var runningMassAction = false
    @State private var destination: AdminDestination?
    /// The filter behind the rows on screen. Actions on the whole list use
    /// it, not search text typed since.
    @State private var loadedFilter: [String: JSONValue] = [:]
    /// The chips in use, by field.
    @State private var chosen: [String: ChosenFilter] = [:]
    /// An object filter whose picker is open.
    @State private var picking: Filter?
    /// Bumped by each fresh load: an older one's answer is dropped, so a
    /// quick change of filters shows the last one's rows.
    @State private var generation = 0

    private var schema: AdminSchema? { model.schema }
    private var view: ResolvedView? { schema?.resolve(viewName) }
    private var list: ListSpec? { schema?.list(for: viewName) }
    private var baseFilter: [String: JSONValue] {
        (list?.filtersStatic ?? [:]).merging(filter) { _, extra in extra }
    }
    private var canSearch: Bool { list?.searchField != nil }
    private var menuFilters: [Filter] { AdminFilterBar.usable(list, fixed: baseFilter, model: model) }

    private func can(_ operation: AdminOperation) -> Bool {
        guard let view, let access = model.access else { return false }
        return access.can(operation, view)
    }

    var body: some View {
        content
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .overlay { overlay }
            .modifier(SearchIf(enabled: canSearch, text: $search))
            .onSubmit(of: .search) { Task { await load(reset: true) } }
            .onChange(of: search) { _, text in
                if text.isEmpty { Task { await load(reset: true) } }
            }
            .onChange(of: chosen) { Task { await load(reset: true) } }
            .navigationDestination(item: $picking) { filter in
                AdminObjectPicker(
                    model: model, viewName: filter.objectName ?? "", title: filter.label,
                    selection: pickedBinding(filter), multiple: false, nullable: true, editable: true,
                    noneLabel: String(localized: "全部"))
            }
            .task {
                if !loaded { await load(reset: true) }
            }
            .refreshable { await load(reset: true) }
            .confirmationDialog(
                "删除后不能恢复。", isPresented: Binding { deleting != nil } set: { if !$0 { deleting = nil } },
                titleVisibility: .visible, presenting: deleting
            ) { id in
                Button("删除“\(rowTitle(id))”", role: .destructive) { Task { await delete([id]) } }
            }
            .confirmationDialog(
                massActionWarning, isPresented: Binding { massAction != nil } set: { if !$0 { massAction = nil } },
                titleVisibility: .visible, presenting: massAction
            ) { action in
                Button(action.label, role: action.kind == .delete ? .destructive : nil) {
                    Task { await run(massAction: action) }
                }
            }
            .sheet(isPresented: $creating, onDismiss: { Task { await load(reset: true) } }) {
                AdminCreateSheet(model: model, viewName: viewName, preset: list?.filtersStatic ?? [:])
            }
            .navigationDestination(item: $destination) { destination in
                switch destination {
                case .item(DomainDNSView.zoneView, let id, let title):
                    DomainDNSView(model: model, id: id, domain: title)
                case .item(let viewName, let id, let title):
                    AdminFormView(model: model, viewName: viewName, title: title, mode: .existing(id))
                case .list(let viewName, let filter, let title):
                    AdminListView(model: model, viewName: viewName, title: title, filter: filter)
                }
            }
    }

    private var content: some View {
        List {
            if !menuFilters.isEmpty {
                Section {
                    AdminFilterBar(model: model, filters: menuFilters, chosen: $chosen) { picking = $0 }
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
            }
            if let error {
                Section {
                    StatusCard(color: .red, title: String(localized: "出错了"), detail: error)
                }
            }
            let pending = model.unsaved.values.filter { $0.viewName == viewName }.sorted { $0.title < $1.title }
            if !pending.isEmpty {
                Section {
                    ForEach(pending, id: \.id) { edit in
                        StatusCard(
                            color: .red, title: String(localized: "“\(edit.title)”的修改没存上"), detail: String(localized: "\(edit.error)。打开它会再存一次。"))
                    }
                }
            }
            Section {
                ForEach(ids, id: \.self) { id in
                    if let item = items[id] {
                        row(id: id, item: item)
                    }
                }
                if let total, ids.count < total {
                    Button {
                        Task { await load(reset: false) }
                    } label: {
                        HStack {
                            Text("再显示 \(min(50, total - ids.count)) 项")
                            Spacer()
                            if isLoading { ProgressView() }
                        }
                    }
                }
            } footer: {
                if let total, total > 0 {
                    Text("共 \(total) 项").monospacedDigit()
                }
            }
        }
    }

    private func row(id: String, item: JSONValue) -> some View {
        NavigationLink {
            AdminFormView(model: model, viewName: viewName, title: rowTitle(id), mode: .existing(id))
                .onDisappear { Task { await refresh(id) } }
        } label: {
            AdminItemRow(model: model, viewName: viewName, item: item)
        }
        .swipeActions {
            if mayDelete(id) {
                Button("删除", role: .destructive) { deleting = id }
            }
        }
        .contextMenu {
            ForEach(Array((list?.itemActions ?? []).enumerated()), id: \.offset) { _, action in
                menuItem(action, id: id)
            }
        }
    }

    @ViewBuilder
    private func menuItem(_ action: ItemAction, id: String) -> some View {
        let label = action.label
        switch action.kind {
        case .view:
            // Only where the navigation would let the account go too: the
            // edition, its read permission and the web-only list (#73).
            if let target = action.objectName, opens(target) {
                Button(label) { destination = .item(viewName: target, id: id, title: rowTitle(id)) }
            }
        case .query:
            if let target = action.objectName, let field = action.fieldName, opens(target) {
                Button(label) {
                    destination = .list(
                        viewName: target, filter: [field: .string(id)], title: "\(rowTitle(id)) · \(label)")
                }
            }
        case .setProperty:
            if can(.update) {
                Button(label) { Task { await setProperties(action.properties, on: [id]) } }
            }
        case .delete:
            if mayDelete(id) {
                Button(label, role: .destructive) { deleting = id }
            }
        case .separator:
            Divider()
        case .unknown:
            EmptyView()
        }
    }

    private func opens(_ target: String) -> Bool {
        model.access?.isVisible(target, native: AdminModel.native) == true
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        let actions = (list?.massActions ?? []).filter { action in
            switch action.kind {
            case .delete: return can(.destroy)
            case .setProperty: return can(.update)
            default: return false
            }
        }
        if !actions.isEmpty && !ids.isEmpty {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    ForEach(Array(actions.enumerated()), id: \.offset) { _, action in
                        Button(action.label, role: action.kind == .delete ? .destructive : nil) {
                            massAction = action
                        }
                    }
                } label: {
                    Label("对全部", systemImage: "ellipsis")
                }
                // Not until the rows of the filters on screen are in.
                .disabled(runningMassAction || isLoading)
            }
        }
        if can(.create) {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    creating = true
                } label: {
                    Label("添加", systemImage: "plus")
                }
            }
        }
    }

    @ViewBuilder
    private var overlay: some View {
        if !loaded && error == nil {
            ProgressView()
        } else if loaded && ids.isEmpty && error == nil {
            if !search.isEmpty {
                ContentUnavailableView.search(text: search)
                    .inUpperThird()
                    .allowsHitTesting(false)
            } else if !chosen.isEmpty {
                // Below the chips, which stay usable.
                EmptyState(title: String(localized: "没有符合条件的项"), systemImage: "line.3.horizontal.decrease", detail: String(localized: "换个筛选条件，或点左边的“×”清除。"))
                    .padding(.top, 56)
                    .allowsHitTesting(false)
            } else {
                EmptyState(title: String(localized: "这里还是空的"), systemImage: "tray", detail: can(.create) ? String(localized: "点右上角的“+”添加。") : nil)
                    .allowsHitTesting(false)
            }
        }
    }

    private var massActionWarning: String {
        let count = total ?? ids.count
        return String(localized: "对这里的全部 \(count) 项执行，执行后不能撤回。")
    }

    // MARK: Data

    /// Not what the signed-in account stands on: the form says why.
    private func mayDelete(_ id: String) -> Bool {
        guard can(.destroy), let view else { return false }
        return model.protection(view.objectName, id: id) == nil
    }

    private func rowTitle(_ id: String) -> String {
        guard let item = items[id] else { return id }
        return AdminItemRow.title(for: item, model: model, viewName: viewName)
    }

    /// The columns, the label and, for objects with variants, the type.
    private var properties: [String] {
        guard let list, let view, let schema else { return [] }
        var names = list.columns.map(\.name)
        if let label = list.labelProperty { names.append(label) }
        if !schema.variants(of: view.objectName).isEmpty { names.append("@type") }
        return Array(Set(names))
    }

    private func load(reset: Bool) async {
        guard let view else { return }
        // More rows wait for the load under way; a fresh load replaces it.
        if !reset && isLoading { return }
        generation += 1
        let mine = generation
        isLoading = true
        defer {
            if mine == generation {
                isLoading = false
                loaded = true
            }
        }
        // More of the same rows goes on with their filter, whatever the
        // search box and chips hold now.
        var filter = reset ? baseFilter : loadedFilter
        if reset {
            for (field, pick) in chosen { filter.merge(pick.choice.conditions(field)) { _, new in new } }
            if !search.isEmpty, let field = list?.searchField { filter[field] = .string(search) }
        }
        do {
            let page = try await model.service.page(
                view.objectName, filter: filter, position: reset ? 0 : nextPosition, limit: 50,
                properties: properties.isEmpty ? nil : properties)
            guard mine == generation else { return }
            if reset {
                ids = page.ids
                items = page.items
                nextPosition = page.ids.count
            } else {
                ids += page.ids.filter { items[$0] == nil }
                items.merge(page.items) { _, new in new }
                nextPosition += page.ids.count
            }
            // An empty page is the end, whatever the total said (#73).
            total = page.ids.isEmpty && !reset ? ids.count : page.total
            loadedFilter = filter
            error = nil
            await lookUpLabels(page.ordered)
        } catch {
            guard mine == generation else { return }
            self.error = error.localizedDescription
        }
    }

    /// The picker's choice, as the filter chip for an object.
    private func pickedBinding(_ filter: Filter) -> Binding<JSONValue> {
        Binding {
            if case .equals(let id) = chosen[filter.field]?.choice { return .string(id) }
            return .null
        } set: { value in
            if let id = value.stringValue {
                let label = model.label(filter.objectName ?? "", id: id) ?? id
                chosen[filter.field] = ChosenFilter(choice: .equals(id), label: label)
            } else {
                chosen[filter.field] = nil
            }
        }
    }

    /// After an item's page closes: show what changed there, or drop the
    /// row if it was deleted.
    private func refresh(_ id: String) async {
        guard let view, ids.contains(id) else { return }
        // The page's last save lands first.
        for key in model.editKeys(for: id, of: view.objectName) { await model.writes[key]?.value }
        // If this fails the row keeps what it showed; pulling down reloads.
        guard let found = try? await model.service.get(
            view.objectName, ids: [id], properties: properties.isEmpty ? nil : properties)
        else { return }
        if let item = found.first {
            items[id] = item
        } else {
            ids.removeAll { $0 == id }
            items[id] = nil
            if let current = total { total = max(0, current - 1) }
        }
    }

    /// Names for the ids the columns show.
    private func lookUpLabels(_ page: [JSONValue]) async {
        guard let schema, let view, let list else { return }
        var wanted: [String: Set<String>] = [:]
        for item in page {
            guard let name = schema.schemaName(of: view.objectName, type: item.typeName),
                let fields = schema.fields[name]
            else { continue }
            for column in list.columns {
                guard let value = item[column.name] else { continue }
                switch fields.properties[column.name]?.type {
                case .objectId(let target, _):
                    if let id = value.stringValue { wanted[target, default: []].insert(id) }
                case .set(.objectId(let target, _), _, _):
                    wanted[target, default: []].formUnion(value.setMembers)
                default:
                    break
                }
            }
        }
        for (target, ids) in wanted {
            await model.lookUpLabels(target, ids: ids)
        }
    }

    private func delete(_ targets: [String]) async {
        guard let view else { return }
        let targets = targets.filter { model.protection(view.objectName, id: $0) == nil }
        guard !targets.isEmpty else { return }
        do {
            try await model.service.destroy(view.objectName, ids: targets)
            ids.removeAll { targets.contains($0) }
            if let current = total { total = max(0, current - targets.count) }
            Feedback.success()
            await forget(targets)
        } catch {
            Feedback.warning()
            self.error = error.localizedDescription
        }
    }

    /// Deleted items are not listed as unsaved, even when a save of one
    /// was still on its way (and fails now that the item is gone).
    private func forget(_ deleted: [String]) async {
        let objectName = view?.objectName ?? viewName
        for id in deleted {
            for key in model.editKeys(for: id, of: objectName) {
                await model.writes[key]?.value
                model.unsaved[key] = nil
            }
        }
    }

    private func setProperties(_ properties: [String: JSONValue], on targets: [String]) async {
        guard let view else { return }
        do {
            try await model.service.update(view.objectName, ids: targets, properties)
            Feedback.success()
            await load(reset: true)
        } catch {
            Feedback.warning()
            self.error = error.localizedDescription
        }
    }

    private func run(massAction action: ItemAction) async {
        guard let view, !runningMassAction else { return }
        runningMassAction = true
        defer { runningMassAction = false }
        var kept = 0
        var failure: String?
        do {
            let all = try await model.service.allIds(view.objectName, filter: loadedFilter)
            switch action.kind {
            case .delete:
                // Everything but what the signed-in account stands on.
                let doomed = all.filter { model.protection(view.objectName, id: $0) == nil }
                kept = all.count - doomed.count
                try await model.service.destroy(view.objectName, ids: doomed)
                await forget(doomed)
            case .setProperty:
                // Not on what the signed-in account stands on either, where
                // the change touches a field locked for it.
                let touched = Set(action.properties.keys)
                let changed = all.filter { model.lockedFields(view.objectName, id: $0).isDisjoint(with: touched) }
                kept = all.count - changed.count
                try await model.service.update(view.objectName, ids: changed, action.properties)
            default: return
            }
            Feedback.success()
        } catch {
            Feedback.warning()
            failure = error.localizedDescription
        }
        await load(reset: true)
        if let failure {
            error = failure
        } else if kept > 0 {
            error = String(localized: "留下了 \(kept) 项：你自己的账号，和你的权限靠着的域名、群组、角色，不能在这里\(action.kind == .delete ? String(localized: "删") : String(localized: "改"))。")
        }
    }
}

/// `.searchable` only where the list has a text filter.
struct SearchIf: ViewModifier {
    let enabled: Bool
    @Binding var text: String

    func body(content: Content) -> some View {
        if enabled {
            content.searchable(text: $text, prompt: String(localized: "搜索"))
        } else {
            content
        }
    }
}

/// A row: the item's name, then its other columns on one line.
struct AdminItemRow: View {
    let model: AdminModel
    let viewName: String
    let item: JSONValue

    var body: some View {
        let detail = Self.details(for: item, model: model, viewName: viewName)
        VStack(alignment: .leading, spacing: 2) {
            Text(Self.title(for: item, model: model, viewName: viewName))
                .lineLimit(1)
            if !detail.isEmpty {
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .accessibilityElement(children: .combine)
    }

    static func title(for item: JSONValue, model: AdminModel, viewName: String) -> String {
        guard let list = model.schema?.pickerList(for: viewName) else { return item["id"]?.stringValue ?? "" }
        let name = list.labelProperty ?? list.columns.first?.name
        let value = name.map { text(item, column: $0, model: model, viewName: viewName) } ?? ""
        return value == "—" || value.isEmpty ? (item["id"]?.stringValue ?? "") : value
    }

    static func details(for item: JSONValue, model: AdminModel, viewName: String) -> String {
        guard let list = model.schema?.pickerList(for: viewName) else { return "" }
        let titleColumn = list.labelProperty ?? list.columns.first?.name
        return list.columns
            .filter { $0.name != titleColumn }
            .map { text(item, column: $0.name, model: model, viewName: viewName) }
            .filter { $0 != "—" && !$0.isEmpty }
            .joined(separator: " · ")
    }

    /// One column of an item as text: enums by label, ids by name.
    static func text(_ item: JSONValue, column: String, model: AdminModel, viewName: String) -> String {
        guard let schema = model.schema else { return "" }
        let objectName = schema.resolve(viewName)?.objectName ?? viewName
        if column == "@type" {
            guard let type = item.typeName else { return "—" }
            return schema.variantLabel(of: objectName, type: type) ?? type
        }
        guard let name = schema.schemaName(of: objectName, type: item.typeName),
            let field = schema.fields[name]?.properties[column]
        else {
            return schema.summary(item[column], type: .unknown(""))
        }
        switch field.type {
        case .objectId(let target, _):
            guard let id = item[column]?.stringValue else { return "—" }
            return model.label(target, id: id) ?? id
        case .set(.objectId(let target, _), _, _):
            let names = (item[column]?.setMembers ?? []).map { model.label(target, id: $0) ?? $0 }
            return names.isEmpty ? "—" : names.joined(separator: String(localized: "、"))
        default:
            return schema.summary(item[column], type: field.type)
        }
    }
}
