import JMAP
import KeelAdmin
import SwiftUI

extension Binding where Value == JSONValue {
    /// One property of an object value.
    func member(_ key: String) -> Binding<JSONValue> {
        Binding(
            get: { wrappedValue[key] ?? .null },
            set: { newValue in
                var object = wrappedValue.objectValue ?? [:]
                if newValue == .null && object[key] == nil { return }
                object[key] = newValue
                wrappedValue = .object(object)
            })
    }

    /// One entry of a list or map. Writes to an entry that is gone are
    /// dropped: a field's last commit as it leaves the screen must not
    /// bring back an entry that was just deleted.
    func entry(_ key: String) -> Binding<JSONValue> {
        Binding(
            get: { wrappedValue[key] ?? .null },
            set: { newValue in
                guard var object = wrappedValue.objectValue, object[key] != nil else { return }
                object[key] = newValue
                wrappedValue = .object(object)
            })
    }
}

/// The sections of an object's form, for any value: a whole item, a new
/// one, or a nested object.
struct AdminFieldSections: View {
    let model: AdminModel
    /// The view or object whose form to use.
    let viewName: String
    let objectName: String
    @Binding var value: JSONValue
    /// A new item: immutable fields are editable, server-set ones hidden.
    let creating: Bool
    let editable: Bool
    /// Show secrets in clear (right after the server made them).
    var revealsSecrets = false
    /// Shown, not changed: what gives the signed-in account its rights.
    var locked: Set<String> = []

    var body: some View {
        if let schema = model.schema,
            let form = schema.form(for: viewName, objectName: objectName, type: value.typeName)
        {
            ForEach(form.sections) { section in
                let shown = section.fields.filter { formField in
                    guard let field = form.fields.properties[formField.name] else { return false }
                    if creating && field.update == .serverSet { return false }
                    return model.access?.shows(field) ?? true
                }
                if !shown.isEmpty {
                    Section {
                        ForEach(shown) { formField in
                            if let field = form.fields.properties[formField.name] {
                                AdminFieldRow(
                                    model: model, formField: formField, field: field,
                                    value: $value.member(formField.name),
                                    editable: editable && field.isEditable(creating: creating)
                                        && !locked.contains(formField.name),
                                    revealsSecrets: revealsSecrets)
                            }
                        }
                    } header: {
                        if let title = section.title, !title.isEmpty {
                            Text(title)
                        }
                    } footer: {
                        if editable && shown.contains(where: { locked.contains($0.name) }) {
                            Text(AdminSelf.lockedNote)
                        }
                    }
                }
            }
        }
    }
}

/// An existing item (or a singleton): every change is saved a moment after
/// it is made, and when leaving.
struct AdminFormView: View {
    enum Mode: Hashable {
        case existing(String)
    }

    let model: AdminModel
    let viewName: String
    let title: String
    let mode: Mode

    @State private var draft: AdminDraft?
    @State private var error: String?
    @State private var saveError: String?
    @State private var deleteError: String?
    @State private var discards = 0
    @State private var saveTask: Task<Void, Never>?
    @State private var isSaving = false
    /// Saved, but the server's copy could not be read back (its new list
    /// numbers, a secret it made): nothing more is sent until the item is
    /// read again.
    @State private var needsReload = false
    /// What stopped it was a removal the server may or may not have made.
    @State private var removalUnknown = false
    @State private var confirmsDelete = false
    @Environment(\.dismiss) private var dismiss

    private var id: String {
        switch mode {
        case .existing(let id): return id
        }
    }

    private var view: ResolvedView? { model.schema?.resolve(viewName) }

    private var canUpdate: Bool {
        guard let view, let access = model.access else { return false }
        return access.can(.update, view)
    }

    /// Items opened from a list can be deleted; a view that only shows part
    /// of an item (its DNS zone) cannot. Neither can what the signed-in
    /// account stands on (`protection`).
    private var mayDestroy: Bool {
        guard let view, let access = model.access, view.kind == .object else { return false }
        let isListView = viewName == view.objectName || model.schema?.lists[viewName] != nil
        return isListView && access.can(.destroy, view)
    }

    private var protection: String? {
        guard let view else { return nil }
        return model.protection(view.objectName, id: id)
    }

    private var current: Binding<JSONValue> {
        Binding(get: { draft?.current ?? .object([:]) }, set: { draft?.current = $0 })
    }

    var body: some View {
        Form {
            if let error {
                Section {
                    StatusCard(color: .red, title: String(localized: "打不开"), detail: error)
                }
            }
            if let deleteError {
                Section {
                    StatusCard(color: .red, title: String(localized: "没能删除"), detail: deleteError)
                }
            }
            if let saveError {
                Section {
                    StatusCard(color: .red, title: needsReload ? String(localized: "需要重新读取") : String(localized: "没能存到服务器"), detail: saveError)
                    if needsReload {
                        Button("重新读取") { Task { await reload() } }
                    } else if canUpdate && !isSaving && draft?.isChanged == true {
                        Button("再存一次") { flush() }
                        // A change the server keeps refusing (a list below
                        // its minimum) must not leave the form stuck.
                        Button("放弃修改", role: .destructive) { discard() }
                    }
                }
            }
            if viewName == "x:Domain", draft != nil {
                Section {
                    NavigationLink {
                        DomainDNSView(model: model, id: id, domain: title)
                    } label: {
                        HStack {
                            Text("DNS 记录")
                            Spacer()
                            if let zone = draft?.current["dnsZoneFile"]?.stringValue {
                                Text("\(DNSZone.parse(zone).count) 条")
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            if let view, draft != nil {
                AdminFieldSections(
                    model: model, viewName: viewName, objectName: view.objectName, value: current, creating: false,
                    editable: canUpdate && !needsReload, locked: model.lockedFields(view.objectName, id: id))
                if mayDestroy {
                    Section {
                        Button("删除", role: .destructive) { confirmsDelete = true }
                            .frame(maxWidth: .infinity)
                            .disabled(protection != nil)
                    } footer: {
                        if let protection { Text(protection) }
                    }
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isSaving {
                ToolbarItem(placement: .topBarTrailing) { ProgressView() }
            }
        }
        .overlay {
            if draft == nil && error == nil { ProgressView() }
        }
        .task {
            if draft == nil { await load() }
        }
        .onChange(of: draft?.current) { scheduleSave() }
        // Back from a nested editor, whose changes went into the draft.
        .onAppear { scheduleSave() }
        .onDisappear { flush() }
        .environment(\.adminSaveNow, AdminSaveNow { flush() })
        .environment(\.adminDiscards, discards)
        .environment(\.adminRemovalPending, draft?.removesListItems == true)
        .confirmationDialog("删除后不能恢复。", isPresented: $confirmsDelete, titleVisibility: .visible) {
            Button("删除“\(title)”", role: .destructive) { Task { await delete() } }
        }
    }

    private func load() async {
        guard let view else {
            error = String(localized: "服务器的界面描述里没有这一页")
            return
        }
        // A save from this page's last visit lands first.
        await model.writes[unsavedKey]?.value
        do {
            let item = try await model.service.get(view.objectName, id: id)
            var loaded = AdminDraft(item.objectValue ?? [:])
            if let unsaved = model.unsaved[unsavedKey] {
                // Changes that did not reach the server last time, on top
                // of what it has now; they go again.
                loaded.current = unsaved.draft.current
                loaded.rebase(sent: .object(unsaved.draft.original), onto: item.objectValue ?? [:])
                if loaded.isChanged {
                    saveError = unsaved.error
                } else {
                    // The server has it all already.
                    model.unsaved[unsavedKey] = nil
                }
            }
            draft = loaded
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private var unsavedKey: String { UnsavedAdminEdit.key(viewName, id) }

    /// The edits, kept for after the item is read again. A removal the
    /// server may already have made is left out (the lists stay as they
    /// were), so it cannot go twice; a removal made since the last save
    /// went out is kept.
    private func keepForReload() {
        guard var kept = draft else { return }
        if removalUnknown { kept = kept.keepingListsAsTheyWere() }
        guard kept.isChanged else {
            model.unsaved[unsavedKey] = nil
            return
        }
        model.unsaved[unsavedKey] = UnsavedAdminEdit(
            viewName: viewName, id: id, title: title, draft: kept, error: saveError ?? "")
    }

    private func reload() async {
        needsReload = false
        removalUnknown = false
        saveError = nil
        draft = nil
        await load()
    }

    /// Saves after a short pause. Only the pause is cancelled, never a
    /// write already sent: a patch the server applied must not go twice
    /// (removing list item 0 twice removes two items).
    private func scheduleSave() {
        saveTask?.cancel()
        if draft?.isChanged == false {
            // Changed back to what the server has: nothing is left unsaved.
            model.unsaved[unsavedKey] = nil
            if !needsReload { saveError = nil }
        } else if needsReload {
            // Nothing goes until the item is read again (a field that was
            // being edited commits as it turns read-only): kept, so the
            // reload carries it.
            keepForReload()
        }
        guard canUpdate, !needsReload, draft?.isChanged == true else { return }
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            startSaving()
        }
    }

    private func flush() {
        saveTask?.cancel()
        guard canUpdate, !needsReload, draft?.isChanged == true else { return }
        startSaving()
    }

    /// One write at a time, also across visits to this item: a save from
    /// a page closed a moment ago goes first. What changed meanwhile goes
    /// right after.
    private func startSaving() {
        guard !isSaving else { return }
        isSaving = true
        let previous = model.writes[unsavedKey]
        model.writes[unsavedKey] = Task {
            defer { isSaving = false }
            await previous?.value
            await save()
        }
    }

    private func save() async {
        while let view, let draft, draft.isChanged, !needsReload {
            // Checked again before each try: what the account stands on may
            // have changed since the edit (a role, its own domain), and a
            // retry must not send a field locked now, nor a part of one (#73).
            let locked = model.lockedFields(view.objectName, id: id)
            if let field = draft.patch.keys.lazy.map({ String($0.split(separator: "/").first ?? "") }).first(where: { locked.contains($0) }) {
                saveError = String(localized: "“\(field)”现在不能改，放弃修改后再存")
                return
            }
            let sent = draft.current
            do {
                try await model.service.update(view.objectName, id: id, draft.patch)
            } catch {
                Feedback.warning()
                if draft.removesListItems && !AdminError.isRefusal(error) {
                    // The removal may have reached the server without the
                    // answer reaching us; sent again, it would remove the
                    // next item. Read first; the rest of the edits go
                    // again after that, the removal is redone by hand.
                    let message = String(localized: "没能确认删除有没有存上（\(error.localizedDescription)）。重新读取后看看列表，需要的话再删一次。")
                    needsReload = true
                    removalUnknown = true
                    saveError = message
                    keepForReload()
                    return
                }
                saveError = error.localizedDescription
                // Kept by the model, so closing this page does not lose
                // it: the list says so, and opening the item sends it again.
                if let latest = self.draft {
                    model.unsaved[unsavedKey] = UnsavedAdminEdit(
                        viewName: viewName, id: id, title: title, draft: latest, error: error.localizedDescription)
                }
                return
            }
            saveError = nil
            model.unsaved[unsavedKey] = nil
            // Take the server's copy (with what it filled in), keeping
            // edits made meanwhile. A list with an item removed stayed
            // locked until now, so those edits do not depend on old numbers.
            do {
                let fresh = try await model.service.get(view.objectName, id: id).objectValue ?? [:]
                self.draft?.rebase(sent: sent, onto: fresh)
            } catch {
                // What the server now has is unknown: lists it numbered
                // afresh, secrets it made (which a later patch of the whole
                // list would overwrite). Nothing more goes until it is read.
                self.draft?.original = sent.objectValue ?? [:]
                needsReload = true
                saveError = String(localized: "已保存，但没能读回服务器上的最新内容：\(error.localizedDescription)")
                // Edits made while this save was out are kept, and go
                // again on top of what the reload brings.
                keepForReload()
            }
        }
    }

    /// Back to what the server has.
    private func discard() {
        saveTask?.cancel()
        guard let original = draft?.original else { return }
        draft?.current = .object(original)
        // A field with the keyboard up drops its text too.
        discards += 1
        model.unsaved[unsavedKey] = nil
        saveError = nil
    }

    private func delete() async {
        guard let view, protection == nil else { return }
        saveTask?.cancel()
        deleteError = nil
        // A save still on its way lands first: after the delete its error
        // would stay on a page for an item that is gone (#73).
        await model.writes[unsavedKey]?.value
        do {
            try await model.service.destroy(view.objectName, ids: [id])
            model.unsaved[unsavedKey] = nil
            draft = nil
            Feedback.success()
            dismiss()
        } catch {
            // Left the page meanwhile: nothing failed.
            guard !error.isCancellation else { return }
            Feedback.warning()
            // Apart from saving errors, which a save clears.
            deleteError = error.localizedDescription
        }
    }
}

// MARK: New items

/// Adds an item to a list: picks the type first when there are several.
struct AdminCreateSheet: View {
    let model: AdminModel
    let viewName: String
    /// The list's fixed filters (`{"@type": "User"}`), which a new item
    /// takes on.
    let preset: [String: JSONValue]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            if let schema = model.schema, let view = schema.resolve(viewName) {
                let variants = schema.variants(of: view.objectName, fixed: preset)
                if variants.count > 1 {
                    AdminVariantList(model: model, view: view, variants: variants, preset: preset, verb: String(localized: "添加")) {
                        dismiss()
                    }
                } else {
                    AdminCreateForm(
                        model: model, viewName: viewName, objectName: view.objectName, type: variants.first?.name,
                        preset: preset, verb: String(localized: "添加"), title: String(localized: "添加")
                    ) {
                        dismiss()
                    }
                }
            }
        }
    }
}

/// Objects that can only be made, such as server actions: pick one, fill
/// it in, run it, see what came back.
struct AdminCreateOnlyView: View {
    let model: AdminModel
    let view: ResolvedView
    let title: String

    var body: some View {
        if let schema = model.schema {
            AdminVariantList(
                model: model, view: view, variants: schema.variants(of: view.objectName), preset: [:], verb: String(localized: "执行"),
                done: nil
            )
            .navigationTitle(title)
        }
    }
}

private struct AdminVariantList: View {
    let model: AdminModel
    let view: ResolvedView
    let variants: [ObjectSchema.Variant]
    let preset: [String: JSONValue]
    let verb: String
    let done: (() -> Void)?

    var body: some View {
        List(variants) { variant in
            NavigationLink(variant.label) {
                AdminCreateForm(
                    model: model, viewName: view.viewName, objectName: view.objectName, type: variant.name,
                    preset: preset, verb: verb, title: variant.label, done: done)
            }
        }
        .navigationTitle(verb == String(localized: "执行") ? String(localized: "操作") : String(localized: "选择类型"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The form for a new item, and afterwards what the server sent back
/// (a generated secret, an action's result).
struct AdminCreateForm: View {
    let model: AdminModel
    let viewName: String
    let objectName: String
    let type: String?
    let verb: String
    let title: String
    /// Closes the sheet; nil on a page (actions), which stays on the result.
    let done: (() -> Void)?

    @State private var value: JSONValue
    @State private var isWorking = false
    @State private var error: String?
    @State private var finished = false
    /// The form as sent, before the server's fields were merged in: what
    /// “再来一次” starts from.
    @State private var submitted: JSONValue?

    init(
        model: AdminModel, viewName: String, objectName: String, type: String?, preset: [String: JSONValue],
        verb: String, title: String, done: (() -> Void)? = nil
    ) {
        self.model = model
        self.viewName = viewName
        self.objectName = objectName
        self.type = type
        self.verb = verb
        self.title = title
        self.done = done
        var initial = model.schema?.newObject(objectName, type: type).objectValue ?? [:]
        let known = model.schema?.form(for: viewName, objectName: objectName, type: type)?.fields.properties ?? [:]
        for (key, value) in preset where known[key] != nil || key == "@type" {
            initial[key] = value
        }
        _value = State(initialValue: .object(initial))
    }

    var body: some View {
        Form {
            if let error {
                Section {
                    StatusCard(color: .red, title: verb == String(localized: "执行") ? String(localized: "没能执行") : String(localized: "没能添加"), detail: error)
                }
            }
            if finished {
                Section {
                    StatusCard(color: .green, title: verb == String(localized: "执行") ? String(localized: "已执行") : String(localized: "已添加"), detail: resultNote)
                }
            }
            AdminFieldSections(
                model: model, viewName: viewName, objectName: objectName, value: $value, creating: !finished,
                editable: !finished, revealsSecrets: finished)
            if !finished {
                Section {
                    Button {
                        Task { await submit() }
                    } label: {
                        ZStack {
                            Text(verb).opacity(isWorking ? 0 : 1)
                            if isWorking { ProgressView().tint(.white) }
                        }
                        .submitLabel()
                    }
                    .prominentGlassButton()
                    .disabled(isWorking)
                    .frame(maxWidth: .infinity)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
            } else if done == nil {
                Section {
                    Button("再来一次") {
                        // What was filled in, without what the server added.
                        value = submitted ?? value
                        finished = false
                        error = nil
                    }
                }
            }
        }
        .environment(\.adminCreating, !finished)
        // Closed mid-request, a key would be made with its one-time
        // secret shown to no one.
        .interactiveDismissDisabled(isWorking)
        // Pushed from the list of types (or as an action): no going back
        // either.
        .navigationBarBackButtonHidden(isWorking)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var resultNote: String {
        verb == String(localized: "执行") ? String(localized: "服务器返回的结果在下面。") : String(localized: "下面是服务器生成的内容，有密钥的话只显示这一次。")
    }

    private func submit() async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            let created = try await model.service.create(objectName, AdminDraft(value.objectValue ?? [:]).creation)
            Feedback.success()
            error = nil
            let extras = created.filter { $0.key != "id" }
            // Nothing new to show: a sheet just closes.
            if extras.isEmpty, let done {
                done()
                return
            }
            submitted = value
            var merged = value.objectValue ?? [:]
            for (key, value) in created { merged[key] = value }
            value = .object(merged)
            finished = true
        } catch {
            Feedback.warning()
            self.error = error.localizedDescription
        }
    }
}
