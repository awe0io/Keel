import JMAP
import KeelAdmin
import SwiftUI
import UIKit

private struct AdminCreatingKey: EnvironmentKey {
    static let defaultValue = false
}

/// Asks the form around to save right away.
struct AdminSaveNow {
    var action: @MainActor () -> Void = {}
    @MainActor func callAsFunction() { action() }
}

private struct AdminSaveNowKey: EnvironmentKey {
    static let defaultValue = AdminSaveNow()
}

private struct AdminDiscardsKey: EnvironmentKey {
    static let defaultValue = 0
}

private struct AdminRemovalPendingKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Inside the form for a new item: nested immutable fields can be set.
    var adminCreating: Bool {
        get { self[AdminCreatingKey.self] }
        set { self[AdminCreatingKey.self] = newValue }
    }

    var adminSaveNow: AdminSaveNow {
        get { self[AdminSaveNowKey.self] }
        set { self[AdminSaveNowKey.self] = newValue }
    }

    /// Goes up each time the form's changes are dropped: a field still
    /// being typed in drops what it has too, rather than committing it as
    /// it loses focus.
    var adminDiscards: Int {
        get { self[AdminDiscardsKey.self] }
        set { self[AdminDiscardsKey.self] = newValue }
    }

    /// The form has a list item removed that the server does not have
    /// yet. Removing the last item leaves no gap in the keys to tell.
    var adminRemovalPending: Bool {
        get { self[AdminRemovalPendingKey.self] }
        set { self[AdminRemovalPendingKey.self] = newValue }
    }
}

/// One field of a form, with the control its type calls for. Text is
/// committed when editing ends, so a half-typed value never reaches the
/// server; switches and menus take effect at once.
struct AdminFieldRow: View {
    let model: AdminModel
    let formField: FormField
    let field: Field
    @Binding var value: JSONValue
    let editable: Bool
    var revealsSecrets = false

    private var label: String { formField.label }
    private var summary: String { model.schema?.summary(value, type: field.type) ?? "" }

    var body: some View {
        switch field.type {
        case .boolean:
            Toggle(label, isOn: Binding(get: { value.boolValue ?? false }, set: { value = .bool($0) }))
                .disabled(!editable)
        case .string(let format, let nullable, _):
            stringRow(format: format, nullable: nullable)
        case .number(let format, let nullable, _, _):
            if editable {
                AdminNumberField(label: label, format: format, nullable: nullable, value: $value)
            } else {
                LabeledContent(label, value: summary)
            }
        case .enumeration(let name, let nullable):
            if editable {
                AdminEnumPicker(model: model, label: label, enumName: name, nullable: nullable, value: $value)
            } else {
                LabeledContent(label, value: summary)
            }
        case .objectId(let target, let nullable):
            AdminObjectIdRow(model: model, label: label, target: target, nullable: nullable, editable: editable, value: $value)
        case .object(let name, let nullable):
            if value.isNull && !editable {
                LabeledContent(label, value: String(localized: "未设置"))
            } else {
                NavigationLink {
                    AdminObjectEditor(
                        model: model, objectName: name, title: label, value: $value, editable: editable, nullable: nullable)
                } label: {
                    LabeledContent(label, value: value.isNull ? String(localized: "未设置") : summary)
                }
            }
        case .objectList(let name, _, let maxItems):
            NavigationLink {
                AdminObjectListEditor(
                    model: model, objectName: name, title: label, value: $value, editable: editable, maxItems: maxItems)
            } label: {
                LabeledContent(label, value: summary)
            }
        case .set(let element, _, let maxItems):
            NavigationLink {
                AdminSetEditor(
                    model: model, element: element, title: label, value: $value, editable: editable, maxItems: maxItems)
            } label: {
                LabeledContent(label, value: setSummary(element))
            }
        case .map(let key, let mapValue, _):
            NavigationLink {
                AdminMapEditor(
                    model: model, keyType: key, valueType: mapValue, title: label, keyLabel: formField.keyLabel,
                    valueLabel: formField.valueLabel, value: $value, editable: editable)
            } label: {
                LabeledContent(label, value: summary)
            }
        case .utcDateTime(let nullable):
            AdminDateRow(label: label, nullable: nullable, editable: editable, value: $value, summary: summary)
        case .blobId, .unknown:
            LabeledContent(label, value: summary)
        }
    }

    @ViewBuilder
    private func stringRow(format: StringFormat, nullable: Bool) -> some View {
        switch format {
        case .text, .html, .sieve:
            NavigationLink {
                AdminTextPage(
                    title: label, value: $value, editable: editable, monospaced: format != .text, nullable: nullable)
            } label: {
                LabeledContent(label, value: summary)
            }
        case .secret, .secretText:
            if revealsSecrets, let secret = value.stringValue, !secret.isEmpty, secret != maskedSecret {
                AdminRevealedSecret(label: label, secret: secret)
            } else if editable && format == .secretText {
                // A key or certificate runs over many lines: a one-line
                // secure field would lose them.
                NavigationLink {
                    AdminTextPage(title: label, value: $value, editable: true, monospaced: true, nullable: nullable, secret: true)
                } label: {
                    LabeledContent(label, value: summary)
                }
            } else if editable {
                AdminTextField(
                    label: label, placeholder: value == .string(maskedSecret) ? String(localized: "已设置") : String(localized: "未设置"), format: format,
                    nullable: nullable, secure: true, value: $value)
            } else {
                LabeledContent(label, value: summary)
            }
        default:
            if editable {
                AdminTextField(
                    label: label, placeholder: formField.placeholder, format: format, nullable: nullable, secure: false,
                    value: $value)
            } else {
                LabeledContent(label) {
                    Text(summary).textSelection(.enabled)
                }
            }
        }
    }

    private func setSummary(_ element: FieldType) -> String {
        if case .objectId(let target, _) = element {
            let names = value.setMembers.map { model.label(target, id: $0) ?? $0 }
            if names.isEmpty { return String(localized: "无") }
            return names.count <= 3 ? names.joined(separator: String(localized: "、")) : String(localized: "\(names.count) 项")
        }
        return summary
    }
}

// MARK: Text

struct AdminTextField: View {
    let label: String
    let placeholder: String?
    let format: StringFormat
    let nullable: Bool
    let secure: Bool
    @Binding var value: JSONValue
    @State private var text = ""
    @FocusState private var focused: Bool
    @Environment(\.adminCreating) private var creating
    @Environment(\.adminDiscards) private var discards

    private var keyboard: UIKeyboardType {
        switch format {
        case .emailAddress: return .emailAddress
        case .uri: return .URL
        case .ipAddress, .ipNetwork, .socketAddress: return .numbersAndPunctuation
        default: return .default
        }
    }

    var body: some View {
        LabeledContent(label) {
            Group {
                if secure {
                    SecureField(label, text: $text, prompt: Text(placeholder ?? ""))
                } else {
                    TextField(label, text: $text, prompt: Text(placeholder ?? ""))
                        .keyboardType(keyboard)
                }
            }
            .multilineTextAlignment(.trailing)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .focused($focused)
            .submitLabel(.done)
            .onSubmit(commit)
        }
        .onAppear { text = shown(value) }
        .onChange(of: focused) { _, isFocused in
            if !isFocused { commit() }
        }
        // A new item is sent with whatever is typed when 添加 is tapped,
        // even if the field still has the keyboard.
        .onChange(of: text) { if creating { commit() } }
        .onChange(of: value) { _, newValue in
            if !focused { text = shown(newValue) }
        }
        .onChange(of: discards) { text = shown(value) }
        .onDisappear { commit() }
    }

    /// A masked secret shows as an empty field with “已设置” as the prompt.
    private func shown(_ value: JSONValue) -> String {
        guard let string = value.stringValue, string != maskedSecret else { return "" }
        return string
    }

    private func commit() {
        let next: JSONValue
        if text.isEmpty {
            // Leaving a secret empty keeps the one the server has.
            if secure && value == .string(maskedSecret) { return }
            next = nullable ? .null : ""
        } else {
            next = .string(text)
        }
        if next != value { value = next }
    }
}

private struct AdminRevealedSecret: View {
    let label: String
    let secret: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label).font(.footnote).foregroundStyle(.secondary)
            Text(secret)
                .font(.body.monospaced())
                .textSelection(.enabled)
            Button {
                Clipboard.copy(secret, expiresIn: 300)
                copied = true
                Feedback.success()
            } label: {
                Label(copied ? String(localized: "已拷贝") : String(localized: "拷贝"), systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
        }
        .padding(.vertical, 4)
    }
}

/// Several lines (a description, HTML, a Sieve script, a DNS zone) on a
/// page of their own.
struct AdminTextPage: View {
    let title: String
    @Binding var value: JSONValue
    let editable: Bool
    let monospaced: Bool
    let nullable: Bool
    /// A secret the server masks: the page opens empty, and leaving it
    /// empty keeps the one the server has.
    var secret = false
    @State private var text = ""
    /// What the page opened with: only a change to it goes back.
    @State private var opened = ""
    @State private var copied = false

    private var font: Font { monospaced ? .callout.monospaced() : .body }

    var body: some View {
        Group {
            if editable {
                TextEditor(text: $text)
                    .font(font)
                    .textInputAutocapitalization(monospaced ? .never : .sentences)
                    .autocorrectionDisabled(monospaced)
                    .padding(.horizontal, 12)
                    .overlay(alignment: .topLeading) {
                        if secret && text.isEmpty {
                            Text(value == .string(maskedSecret) ? "已设置。留空就保留原来的。" : "未设置")
                                .font(font)
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, 17)
                                .padding(.vertical, 8)
                                .allowsHitTesting(false)
                        }
                    }
            } else {
                ScrollView {
                    Text(text.isEmpty ? "—" : text)
                        .font(font)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                }
            }
        }
        .background(Color.keelSurface)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Clipboard.copy(text, expiresIn: secret ? 300 : nil)
                    copied = true
                    Feedback.success()
                } label: {
                    Label(copied ? String(localized: "已拷贝") : String(localized: "拷贝"), systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .disabled(text.isEmpty)
            }
        }
        .onAppear {
            let current = value.stringValue ?? ""
            text = secret && current == maskedSecret ? "" : current
            opened = text
        }
        // Also when the page turned read-only while it was open (the form
        // stopped saving): what was typed is kept for after the reload.
        .onDisappear {
            guard text != opened else { return }
            let next: JSONValue = text.isEmpty && nullable ? .null : .string(text)
            if next != value { value = next }
        }
    }
}

// MARK: Numbers

/// A number; durations and sizes with a unit menu (stored in milliseconds
/// and bytes).
struct AdminNumberField: View {
    let label: String
    let format: NumberFormat
    let nullable: Bool
    @Binding var value: JSONValue
    @State private var text = ""
    @State private var unit = ValueUnit(label: "", factor: 1)
    /// What `show` put in the field, to tell the user's changes from it.
    @State private var shownText = ""
    @State private var shownUnit = ValueUnit(label: "", factor: 1)
    @FocusState private var focused: Bool
    @Environment(\.adminCreating) private var creating
    @Environment(\.adminDiscards) private var discards

    private var units: [ValueUnit] {
        switch format {
        case .duration: return ValueUnit.durations
        case .size: return ValueUnit.sizes
        default: return []
        }
    }

    var body: some View {
        LabeledContent(label) {
            HStack(spacing: 8) {
                TextField(label, text: $text, prompt: Text(nullable ? String(localized: "不设") : "0"))
                    // The number pads have no minus sign; some settings take one.
                    .keyboardType(.numbersAndPunctuation)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .focused($focused)
                if !units.isEmpty {
                    Picker(label, selection: $unit) {
                        ForEach(units) { unit in
                            Text(unit.label).tag(unit)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                }
            }
        }
        .onAppear { show(value) }
        .onChange(of: focused) { _, isFocused in
            if !isFocused { commit() }
        }
        .onChange(of: unit) { commit() }
        .onChange(of: text) { if creating { commit() } }
        .onChange(of: value) { _, newValue in
            if !focused { show(newValue) }
        }
        .onChange(of: discards) { show(value) }
        .onDisappear { commit() }
    }

    private func show(_ value: JSONValue) {
        defer {
            shownText = text
            shownUnit = unit
        }
        guard let number = value.doubleValue else {
            text = ""
            if !units.isEmpty && !units.contains(unit) { unit = units[units.count > 1 ? 1 : 0] }
            return
        }
        if !units.isEmpty {
            unit = ValueUnit.best(for: number, in: units)
            text = AdminFormat.number(number / unit.factor)
        } else {
            text = AdminFormat.number(number)
        }
    }

    /// Only what the user changed goes back: opening and leaving a page
    /// never rewrites a value.
    private func commit() {
        guard text != shownText || unit != shownUnit else { return }
        let trimmed = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let next: JSONValue
        if trimmed.isEmpty {
            next = nullable ? .null : value
        } else if let number = Double(trimmed) {
            let scaled = units.isEmpty ? number : number * unit.factor
            if !scaled.isFinite {
                next = value
            } else if format == .float {
                next = .double(scaled)
            } else if let whole = Int(exactly: scaled.rounded()) {
                next = .int(whole)
            } else {
                // Too large for a whole number: keep what was there.
                next = value
            }
        } else {
            next = value
        }
        if next != value {
            value = next
        } else if !focused && (text != shownText || unit != shownUnit) {
            // Not a number it can take: show the value again.
            show(value)
        }
    }
}

// MARK: Choices

struct AdminEnumPicker: View {
    let model: AdminModel
    let label: String
    let enumName: String
    let nullable: Bool
    @Binding var value: JSONValue

    private var cases: [EnumCase] { model.schema?.enumCases(enumName) ?? [] }

    private var selection: Binding<String> {
        Binding(get: { value.stringValue ?? "" }, set: { value = $0.isEmpty ? .null : .string($0) })
    }

    var body: some View {
        // Long lists (languages, time zones) on a page of their own.
        if cases.count > 12 {
            picker.pickerStyle(.navigationLink)
        } else {
            picker.pickerStyle(.menu)
        }
    }

    private var picker: some View {
        Picker(label, selection: selection) {
            if nullable {
                Text("无").tag("")
            }
            ForEach(cases) { option in
                Text(option.label).tag(option.name)
            }
        }
    }
}

struct AdminObjectIdRow: View {
    let model: AdminModel
    let label: String
    let target: String
    let nullable: Bool
    let editable: Bool
    @Binding var value: JSONValue

    private var shown: String {
        guard let id = value.stringValue else { return String(localized: "无") }
        return model.label(target, id: id) ?? id
    }

    var body: some View {
        Group {
            if editable {
                NavigationLink {
                    AdminObjectPicker(
                        model: model, viewName: target, title: label, selection: $value, multiple: false,
                        nullable: nullable, editable: true)
                } label: {
                    LabeledContent(label, value: shown)
                }
            } else {
                LabeledContent(label, value: shown)
            }
        }
        .task(id: value) {
            if let id = value.stringValue { await model.lookUpLabels(target, ids: [id]) }
        }
    }
}

/// Picks one item (an id) or several (a set of ids) of another object.
struct AdminObjectPicker: View {
    let model: AdminModel
    let viewName: String
    let title: String
    @Binding var selection: JSONValue
    let multiple: Bool
    let nullable: Bool
    let editable: Bool
    /// The first row's name when nothing is chosen ("全部" for a filter).
    var noneLabel = String(localized: "无")

    @State private var ids: [String] = []
    @State private var items: [String: JSONValue] = [:]
    @State private var total: Int?
    @State private var search = ""
    /// The filter behind the rows on screen; more of them use it too.
    @State private var loadedFilter: [String: JSONValue] = [:]
    @State private var error: String?
    @State private var loaded = false
    @State private var isLoading = false
    @State private var typedId = ""
    @Environment(\.dismiss) private var dismiss

    private var view: ResolvedView? { model.schema?.resolve(viewName) }
    private var list: ListSpec? { model.schema?.pickerList(for: viewName) }
    private static let pageSize = 100

    /// Whether the items can be listed here: a list to show, on an
    /// edition that has them, and the account may read them (#73).
    private var listable: Bool {
        guard let view, list != nil else { return false }
        return model.access?.can(.get, view) ?? true
    }

    private var chosen: Set<String> {
        multiple ? Set(selection.setMembers) : Set([selection.stringValue].compactMap { $0 })
    }

    var body: some View {
        List {
            if let error {
                Section {
                    StatusCard(color: .red, title: String(localized: "出错了"), detail: error)
                }
            }
            if !listable && editable {
                // Nothing to list it from (a JMAP principal, say, or
                // objects this account may not read): type the id.
                Section {
                    TextField("id", text: $typedId)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { if editable && !typedId.isEmpty { toggle(typedId) } }
                } footer: {
                    if view != nil && list != nil {
                        Text("这个账户看不到这类对象的列表，可以直接填它的 id。")
                    } else {
                        Text("Keel 还不能列出这类对象，可以直接填它的 id。")
                    }
                }
            }
            if nullable && !multiple {
                Button {
                    selection = .null
                    dismiss()
                } label: {
                    row(noneLabel, selected: selection.isNull)
                }
                .disabled(!editable)
            }
            ForEach(ids, id: \.self) { id in
                Button {
                    toggle(id)
                } label: {
                    row(items[id].map { AdminItemRow.title(for: $0, model: model, viewName: viewName) } ?? id,
                        selected: chosen.contains(id))
                }
                .disabled(!editable)
            }
            if let total, ids.count < total {
                Button {
                    Task { await load(more: true) }
                } label: {
                    HStack {
                        Text("再显示 \(min(Self.pageSize, total - ids.count)) 项")
                        Spacer()
                        if isLoading { ProgressView() }
                    }
                }
            }
            // Chosen ids that this page does not list (yet).
            ForEach(chosen.filter { items[$0] == nil }.sorted(), id: \.self) { id in
                Button {
                    toggle(id)
                } label: {
                    row(model.label(viewName, id: id) ?? id, selected: true)
                }
                .disabled(!editable)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .modifier(SearchIf(enabled: list?.searchField != nil, text: $search))
        .onSubmit(of: .search) { Task { await load() } }
        .onChange(of: search) { _, text in
            if text.isEmpty { Task { await load() } }
        }
        .overlay {
            if !loaded && listable && error == nil { ProgressView() }
        }
        .task {
            if !loaded { await load() }
        }
    }

    private func row(_ text: String, selected: Bool) -> some View {
        HStack {
            Text(text).foregroundStyle(Color.primary)
            Spacer()
            if selected {
                Image(systemName: "checkmark").foregroundStyle(Color.accentColor).fontWeight(.semibold)
            }
        }
        .contentShape(Rectangle())
    }

    private func toggle(_ id: String) {
        Feedback.selection()
        if multiple {
            var members = Set(selection.setMembers)
            if members.contains(id) { members.remove(id) } else { members.insert(id) }
            selection = .idSet(members)
        } else {
            // Its name, for whatever shows the choice (a filter chip).
            if let item = items[id] {
                model.remember(viewName, id: id, label: AdminItemRow.title(for: item, model: model, viewName: viewName))
            }
            selection = .string(id)
            dismiss()
        }
    }

    private func load(more: Bool = false) async {
        guard listable, let view, let list else {
            loaded = true
            return
        }
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        var filter = more ? loadedFilter : list.filtersStatic
        if !more, !search.isEmpty, let field = list.searchField { filter[field] = .string(search) }
        var properties = list.columns.map(\.name)
        if let label = list.labelProperty { properties.append(label) }
        do {
            let page = try await model.service.page(
                view.objectName, filter: filter, position: more ? ids.count : 0, limit: Self.pageSize,
                properties: Array(Set(properties)))
            if more {
                ids += page.ids.filter { items[$0] == nil }
                items.merge(page.items) { _, new in new }
            } else {
                ids = page.ids
                items = page.items
            }
            total = page.total
            loadedFilter = filter
            for (id, item) in page.items {
                model.remember(viewName, id: id, label: AdminItemRow.title(for: item, model: model, viewName: viewName))
            }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        loaded = true
    }
}

// MARK: Dates

struct AdminDateRow: View {
    let label: String
    let nullable: Bool
    let editable: Bool
    @Binding var value: JSONValue
    let summary: String

    private var date: Binding<Date> {
        Binding(
            get: { value.stringValue.flatMap(JMAPCoding.parseDate) ?? Date() },
            set: { value = .string(JMAPCoding.formatDate($0)) })
    }

    var body: some View {
        if !editable {
            LabeledContent(label, value: summary)
        } else if nullable {
            Toggle(
                label,
                isOn: Binding(
                    get: { !value.isNull },
                    set: { value = $0 ? .string(JMAPCoding.formatDate(Date())) : .null }))
            if !value.isNull {
                DatePicker(label, selection: date)
            }
        } else {
            DatePicker(label, selection: date)
        }
    }
}

// MARK: Nested objects and collections

/// A nested object: its type (if it has variants) and its fields.
struct AdminObjectEditor: View {
    let model: AdminModel
    let objectName: String
    let title: String
    @Binding var value: JSONValue
    let editable: Bool
    let nullable: Bool
    @Environment(\.adminCreating) private var creating
    @Environment(\.dismiss) private var dismiss

    private var variants: [ObjectSchema.Variant] { model.schema?.variants(of: objectName) ?? [] }

    private var type: Binding<String> {
        Binding(
            get: { value.typeName ?? "" },
            set: { newType in
                guard newType != value.typeName, let schema = model.schema else { return }
                value = schema.newObject(objectName, type: newType)
            })
    }

    var body: some View {
        Form {
            if !variants.isEmpty && !value.isNull {
                Section {
                    if editable {
                        Picker("类型", selection: type) {
                            ForEach(variants) { variant in
                                Text(variant.label).tag(variant.name)
                            }
                        }
                        .pickerStyle(.menu)
                    } else {
                        LabeledContent(
                            "类型",
                            value: value.typeName.flatMap { model.schema?.variantLabel(of: objectName, type: $0) } ?? "—")
                    }
                }
            }
            if value.isNull {
                Section {
                    if editable, let schema = model.schema {
                        Button("设置") { value = schema.newObject(objectName, type: nil) }
                    } else {
                        Text("未设置").foregroundStyle(.secondary)
                    }
                }
            } else {
                AdminFieldSections(
                    model: model, viewName: objectName, objectName: objectName, value: $value, creating: creating,
                    editable: editable)
                if nullable && editable {
                    Section {
                        Button("清除", role: .destructive) {
                            value = .null
                            dismiss()
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// An ordered list of nested objects: open, add, delete, reorder.
struct AdminObjectListEditor: View {
    let model: AdminModel
    let objectName: String
    let title: String
    @Binding var value: JSONValue
    let editable: Bool
    let maxItems: Int?
    @Environment(\.adminSaveNow) private var saveNow
    @Environment(\.adminCreating) private var creating
    @Environment(\.adminRemovalPending) private var removalPending

    /// An item was removed and the server has not numbered the rest
    /// afresh yet (its keys have a gap until the save is read back). Read
    /// from the list itself, so it holds from the moment of the removal,
    /// through a save that fails, and when an unsaved removal is reopened.
    /// The server always sends lists numbered from 0, so a gap is ours.
    /// A new item is sent whole: its lists are renumbered here instead.
    /// Removing the last item leaves no gap; the form says so (#73).
    private var renumbering: Bool { !creating && (AdminDraft.willRenumber(value) || removalPending) }

    /// Changes wait while the server numbers the items afresh.
    private var canChange: Bool { editable && !renumbering }

    var body: some View {
        let items = value.listItems
        let keys = value.listKeys
        List {
            Section {
                rows(items: items, keys: keys)
            } footer: {
                if renumbering {
                    Text("删掉的项还没存到服务器，存好前这个列表先不能改。没存上的话，回上一页再存一次或放弃修改。")
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if canChange && !items.isEmpty {
                ToolbarItem(placement: .topBarTrailing) { EditButton() }
            }
            if canChange && items.count < (maxItems ?? .max) {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        add()
                    } label: {
                        Label("添加", systemImage: "plus")
                    }
                }
            }
        }
        .overlay {
            if items.isEmpty {
                EmptyState(title: String(localized: "还没有内容"), systemImage: "list.bullet", detail: editable ? String(localized: "点右上角的“+”添加。") : nil)
            }
        }
    }

    private func rows(items: [JSONValue], keys: [String]) -> some View {
        ForEach(Array(keys.enumerated()), id: \.element) { index, key in
            NavigationLink {
                // By key, not position: an item keeps its key (and its
                // secret) when others are removed.
                AdminObjectEditor(
                    model: model, objectName: objectName, title: String(localized: "第 \(index + 1) 项"), value: $value.entry(key),
                    editable: editable, nullable: false)
            } label: {
                Text(describe(items[index], index: index)).lineLimit(2)
            }
            // Opening an item binds its key, which is about to change.
            .disabled(renumbering)
        }
        .onDelete(perform: canChange ? remove : nil)
        .onMove(perform: canChange && canMove ? move : nil)
    }

    /// The type, then the first filled-in field.
    private func describe(_ item: JSONValue, index: Int) -> String {
        guard let schema = model.schema else { return String(localized: "第 \(index + 1) 项") }
        var parts: [String] = []
        if let type = item.typeName {
            parts.append(schema.variantLabel(of: objectName, type: type) ?? type)
        }
        if let form = schema.form(for: objectName, objectName: objectName, type: item.typeName) {
            let first = form.sections.flatMap(\.fields).lazy.compactMap { formField -> String? in
                guard let field = form.fields.properties[formField.name] else { return nil }
                if case .object = field.type { return nil }
                let text = schema.summary(item[formField.name], type: field.type)
                return text == "—" || text == String(localized: "无") ? nil : text
            }.first
            if let first { parts.append(first) }
        }
        return parts.isEmpty ? String(localized: "第 \(index + 1) 项") : parts.joined(separator: " · ")
    }

    /// Reordering renumbers every item, so the list is sent whole. With
    /// secrets in it that would send `****`; such lists keep their order.
    private var canMove: Bool { editable && !AdminDraft.containsMask(value) }

    private func add() {
        guard let schema = model.schema else { return }
        value = value.appendingListItem(schema.newObject(objectName, type: nil))
    }

    /// Saved at once (or, if the form cannot be reached, on its usual
    /// pause): the server then numbers what is left afresh, and the list
    /// waits for that before anything else changes in it. A new item has
    /// nothing on the server yet, so its list just closes up.
    private func remove(_ offsets: IndexSet) {
        if creating {
            var items = value.listItems
            items.remove(atOffsets: offsets)
            value = .list(items)
            return
        }
        value = value.removingListItems(atOffsets: offsets)
        saveNow()
    }

    private func move(_ source: IndexSet, _ destination: Int) {
        var items = value.listItems
        items.move(fromOffsets: source, toOffset: destination)
        value = .list(items)
    }
}

/// A set: checkmarks for enum values, a picker for ids, otherwise a list
/// of strings to add to and delete from.
struct AdminSetEditor: View {
    let model: AdminModel
    let element: FieldType
    let title: String
    @Binding var value: JSONValue
    let editable: Bool
    let maxItems: Int?
    @State private var newMember = ""

    var body: some View {
        Group {
            switch element {
            case .enumeration(let name, _):
                enumChecklist(name)
            case .objectId(let target, _):
                AdminObjectPicker(
                    model: model, viewName: target, title: title, selection: $value, multiple: true, nullable: false,
                    editable: editable)
            default:
                textList
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func enumChecklist(_ name: String) -> some View {
        let members = Set(value.setMembers)
        return List(model.schema?.enumCases(name) ?? []) { option in
            Button {
                Feedback.selection()
                var next = members
                if next.contains(option.name) { next.remove(option.name) } else { next.insert(option.name) }
                value = .idSet(next)
            } label: {
                HStack {
                    Text(option.label).foregroundStyle(Color.primary)
                    Spacer()
                    if members.contains(option.name) {
                        Image(systemName: "checkmark").foregroundStyle(Color.accentColor).fontWeight(.semibold)
                    }
                }
                .contentShape(Rectangle())
            }
            .disabled(!editable)
        }
    }

    private var textList: some View {
        let members = value.setMembers
        return List {
            if editable && members.count < (maxItems ?? .max) {
                Section {
                    HStack {
                        TextField("新的一项", text: $newMember)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.done)
                            .onSubmit(add)
                        Button("添加", action: add)
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.capsule)
                            .disabled(newMember.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
            Section {
                ForEach(members, id: \.self) { member in
                    Text(member).textSelection(.enabled)
                }
                .onDelete(perform: editable ? deleteAction(members) : nil)
            }
        }
        .overlay {
            if members.isEmpty && !editable {
                EmptyState(title: String(localized: "没有内容"), systemImage: "list.bullet")
            }
        }
    }

    private func add() {
        let member = newMember.trimmingCharacters(in: .whitespaces)
        guard !member.isEmpty else { return }
        value = .idSet(Set(value.setMembers + [member]))
        newMember = ""
    }

    private func deleteAction(_ members: [String]) -> (IndexSet) -> Void {
        { offsets in
            var remaining = Set(members)
            for index in offsets { remaining.remove(members[index]) }
            value = .idSet(remaining)
        }
    }
}

/// Keys and values. Each value has the control its type calls for.
struct AdminMapEditor: View {
    let model: AdminModel
    let keyType: FieldType
    let valueType: FieldType
    let title: String
    let keyLabel: String?
    let valueLabel: String?
    @Binding var value: JSONValue
    let editable: Bool
    @State private var addingKey = false
    @State private var newKey = ""

    private var keys: [String] { (value.objectValue ?? [:]).keys.sorted() }

    private func keyText(_ key: String) -> String {
        switch keyType {
        case .enumeration(let name, _): return model.schema?.enumLabel(name, value: key) ?? key
        case .objectId(let target, _): return model.label(target, id: key) ?? key
        default: return key
        }
    }

    var body: some View {
        List {
            ForEach(keys, id: \.self) { key in
                AdminFieldRow(
                    model: model, formField: FormField(name: key, label: keyText(key)),
                    field: Field(type: valueType), value: $value.entry(key), editable: editable)
            }
            .onDelete(perform: editable ? remove : nil)
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if editable {
                ToolbarItem(placement: .topBarTrailing) { addButton }
            }
        }
        .overlay {
            if keys.isEmpty {
                EmptyState(title: String(localized: "还没有内容"), systemImage: "list.bullet", detail: editable ? String(localized: "点右上角的“+”添加。") : nil)
            }
        }
        .alert("添加", isPresented: $addingKey) {
            TextField(keyLabel ?? String(localized: "名称"), text: $newKey)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("添加") { add(newKey) }
            Button("取消", role: .cancel) {}
        }
        .task {
            if case .objectId(let target, _) = keyType {
                await model.lookUpLabels(target, ids: keys)
            }
        }
    }

    private var keyEnum: String? {
        if case .enumeration(let name, _) = keyType { return name }
        return nil
    }

    @ViewBuilder
    private var addButton: some View {
        if let name = keyEnum {
            let remaining = (model.schema?.enumCases(name) ?? []).filter { value[$0.name] == nil }
            Menu {
                ForEach(remaining) { option in
                    Button(option.label) { add(option.name) }
                }
            } label: {
                Label("添加", systemImage: "plus")
            }
            .disabled(remaining.isEmpty)
        } else {
            Button {
                newKey = ""
                addingKey = true
            } label: {
                Label("添加", systemImage: "plus")
            }
        }
    }

    private func add(_ key: String) {
        let key = key.trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty, value[key] == nil, let schema = model.schema else { return }
        var object = value.objectValue ?? [:]
        object[key] = schema.emptyValue(valueType)
        value = .object(object)
    }

    private func remove(_ offsets: IndexSet) {
        let keys = self.keys
        var object = value.objectValue ?? [:]
        for index in offsets { object[keys[index]] = nil }
        value = .object(object)
    }
}
