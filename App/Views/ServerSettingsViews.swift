import JMAP
import KeelCore
import SwiftUI
import UIKit

// Settings kept on the Stalwart server: the automatic reply, filter rules
// and app passwords. Changes go to the server as they are made; what was
// changed in the web admin shows up here too.

// MARK: Automatic reply

struct VacationView: View {
    let account: AccountModel
    let service: MailService
    @State private var vacation: VacationResponse?
    @State private var saved: VacationResponse?
    @State private var error: String?
    @State private var pause: Task<Void, Never>?
    @State private var isWriting = false
    /// The account's unsaved edit as this page last put it there or took
    /// it up; another window's is not this page's to clear.
    @State private var kept: VacationResponse?

    var body: some View {
        Form {
            if let error {
                Section {
                    StatusCard(color: .red, title: String(localized: "没能存到服务器"), detail: error)
                }
            }
            if vacation != nil {
                Section {
                    Toggle("自动回复", isOn: field(\.isEnabled))
                } footer: {
                    Text("开着的时候，来信的人会收到下面这封回复。")
                }
                Section("时间") {
                    Toggle("从某天开始", isOn: hasDate(\.fromDate) { Calendar.current.startOfDay(for: Date()) })
                    if vacation?.fromDate != nil {
                        DatePicker("开始", selection: startDay, displayedComponents: .date)
                    }
                    Toggle("到某天结束", isOn: hasDate(\.toDate) { Self.dayAfter(vacation?.fromDate ?? Date()) })
                    if vacation?.toDate != nil {
                        DatePicker("结束", selection: endDay, in: (vacation?.fromDate ?? .distantPast)..., displayedComponents: .date)
                    }
                }
                Section {
                    TextField("主题", text: text(\.subject), prompt: Text("我在休假"))
                    TextEditor(text: replyText)
                        .frame(minHeight: 160)
                        .overlay(alignment: .topLeading) {
                            if replyText.wrappedValue.isEmpty {
                                Text("写点什么，比如什么时候回来、急事找谁。")
                                    .foregroundStyle(.tertiary)
                                    .padding(.top, 8)
                                    .padding(.leading, 5)
                                    .allowsHitTesting(false)
                            }
                        }
                } header: {
                    Text("回复")
                } footer: {
                    if onlyHTML {
                        Text("这条回复是在网页后台用带格式的 HTML 写的，这里显示的是它的文字。改了以后会存成纯文本，格式不再保留。")
                    }
                }
            }
        }
        .navigationTitle("自动回复")
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if vacation == nil && error == nil { ProgressView() }
        }
        .task { await load() }
        .onDisappear { saveNow() }
    }

    private func load() async {
        // A write from this page's last visit (or another window) lands
        // first, so what loads is not older than it.
        await account.vacationWrite?.value
        do {
            let current = try await service.vacationResponse()
            saved = current
            if let unsaved = account.unsavedVacation {
                // Changes that did not reach the server last time: try again.
                kept = unsaved
                vacation = unsaved
                write()
            } else {
                vacation = current
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: Bindings that save

    private func field(_ path: WritableKeyPath<VacationResponse, Bool>) -> Binding<Bool> {
        Binding {
            vacation?[keyPath: path] ?? false
        } set: { value in
            vacation?[keyPath: path] = value
            scheduleSave(after: 0)
        }
    }

    /// The reply's text. One set only as HTML (in the web admin) shows as
    /// its text instead of an empty box: typing into what looks empty
    /// would replace it without anyone seeing it was there.
    private var replyText: Binding<String> {
        Binding {
            vacation?.textBody ?? vacation?.htmlBody.map(ReplyComposer.htmlText) ?? ""
        } set: { value in
            text(\.textBody).wrappedValue = value
        }
    }

    private var onlyHTML: Bool {
        (vacation?.textBody ?? "").isEmpty && !(vacation?.htmlBody ?? "").isEmpty
    }

    private func text(_ path: WritableKeyPath<VacationResponse, String?>) -> Binding<String> {
        Binding {
            vacation?[keyPath: path] ?? ""
        } set: { value in
            vacation?[keyPath: path] = value.isEmpty ? nil : value
            // An HTML version set in the web admin would be sent instead.
            if path == \VacationResponse.textBody { vacation?.htmlBody = nil }
            scheduleSave(after: 1)
        }
    }

    private func hasDate(_ path: WritableKeyPath<VacationResponse, Date?>, default value: @escaping () -> Date) -> Binding<Bool> {
        Binding {
            vacation?[keyPath: path] != nil
        } set: { on in
            vacation?[keyPath: path] = on ? value() : nil
            keepEndAfterStart()
            scheduleSave(after: 0)
        }
    }

    /// Replies start at the beginning of the chosen day.
    private var startDay: Binding<Date> {
        Binding {
            vacation?.fromDate ?? Date()
        } set: { day in
            vacation?.fromDate = Calendar.current.startOfDay(for: day)
            keepEndAfterStart()
            scheduleSave(after: 0.5)
        }
    }

    /// `toDate` is the first moment without replies: the day after the
    /// chosen last day.
    private var endDay: Binding<Date> {
        Binding {
            (vacation?.toDate ?? Self.dayAfter(Date())).addingTimeInterval(-1)
        } set: { day in
            vacation?.toDate = Self.dayAfter(day)
            scheduleSave(after: 0.5)
        }
    }

    /// An end before the start would mean no replies at all.
    private func keepEndAfterStart() {
        if let start = vacation?.fromDate, let end = vacation?.toDate, end <= start {
            vacation?.toDate = Self.dayAfter(start)
        }
    }

    private static func dayAfter(_ day: Date) -> Date {
        let calendar = Calendar.current
        return calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: day)) ?? day
    }

    // MARK: Saving

    /// Text waits for a pause in typing; switches go right away. Only the
    /// wait is cancelled: a write already sent is never cut off.
    private func scheduleSave(after seconds: Double) {
        pause?.cancel()
        pause = Task {
            if seconds > 0 {
                try? await Task.sleep(for: .seconds(seconds))
                guard !Task.isCancelled else { return }
            }
            write()
        }
    }

    private func saveNow() {
        pause?.cancel()
        write()
    }

    /// One write at a time, for the whole account: a page opened again (or
    /// in another window) queues behind the last one. What changed while a
    /// write was out goes right after, so the server ends up with what is
    /// on screen.
    private func write() {
        guard !isWriting else { return }
        isWriting = true
        let previous = account.vacationWrite
        account.vacationWrite = Task {
            defer { isWriting = false }
            await previous?.value
            var sent = false
            while let vacation, vacation != saved {
                do {
                    try await service.setVacationResponse(vacation)
                    saved = vacation
                    sent = true
                    error = nil
                } catch {
                    Feedback.warning()
                    self.error = error.localizedDescription
                    // Kept by the account, so leaving this page does not
                    // lose it; opening it again sends it again. The latest
                    // state, with what changed while this one was out.
                    account.unsavedVacation = self.vacation ?? vacation
                    kept = account.unsavedVacation
                    return
                }
            }
            // Cleared once the server has what this page shows: after this
            // page sent it, or when the kept edit was this page's own (taken
            // back on screen). A page that never loaded, or one that only
            // closed without changes, leaves another window's edit alone.
            if let vacation, vacation == saved, sent || (kept != nil && account.unsavedVacation == kept) {
                account.unsavedVacation = nil
                kept = nil
            }
        }
    }
}

// MARK: Rules

struct RulesView: View {
    let account: AccountModel
    let service: MailService
    @State private var rules: [MailRule]?
    @State private var error: String?
    @State private var adding = false
    @State private var deleted: MailRule?
    @State private var undoTimer: Task<Void, Never>?
    /// The last deletion; true once the server took it.
    @State private var deletion: Task<Bool, Never>?
    @State private var unsaved: UnsavedEdit?
    /// What is still on its way to the server, so a reload of the list
    /// does not show the old state meanwhile: switches (and their target),
    /// edits as shown, deletions.
    @State private var switchingTo: [String: Bool] = [:]
    @State private var pendingEdits: [String: MailRule] = [:]
    @State private var removing: Set<String> = []
    /// The last save of each rule's edits; the next one waits for it.
    @State private var edits: [String: Task<Void, Never>] = [:]
    @State private var editCount: [String: Int] = [:]
    /// Counts changes the server took; a read sent before one of them may
    /// not have it.
    @State private var changes = 0

    /// Changes to a rule the server did not take, kept to try again.
    private struct UnsavedEdit {
        let rule: MailRule
        let form: SimpleRule
    }

    var body: some View {
        List {
            if let error {
                Section {
                    StatusCard(color: .red, title: String(localized: "出错了"), detail: error)
                    if let unsaved {
                        Button("再存一次") { Task { await saveEdit(unsaved.form, of: unsaved.rule) } }
                    }
                }
            }
            if let rules, !rules.isEmpty {
                Section {
                    ForEach(rules) { rule in
                        row(rule)
                    }
                } footer: {
                    Text("新邮件到达时，服务器按顺序检查这些规则。")
                }
            }
        }
        .navigationTitle("收信规则")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    adding = true
                } label: {
                    Label("添加规则", systemImage: "plus")
                }
                .disabled(rules == nil)
            }
        }
        .overlay {
            if rules == nil && error == nil {
                ProgressView()
            } else if rules?.isEmpty == true {
                EmptyState(title: String(localized: "还没有收信规则"), systemImage: "line.3.horizontal.decrease", detail: String(localized: "点右上角的 + 加一条，比如把账单自动归档。"))
            }
        }
        .overlay(alignment: .bottom) {
            if let deleted {
                UndoBar(title: String(localized: "已删除“\(RuleText.title(deleted, account: account))”")) { restore(deleted) }
            }
        }
        .animation(Motion.standard, value: deleted?.id)
        .sheet(isPresented: $adding) {
            NavigationStack {
                RuleEditor(account: account, isNew: true) { form in
                    let rule = form.rule(existing: nil, position: (rules?.map(\.position).max() ?? -1) + 1)
                    try await service.saveMailRule(rule, isNew: true)
                    changes += 1
                    await load()
                }
            }
        }
        .task { await load() }
        .refreshable { await load() }
    }

    @ViewBuilder
    private func row(_ rule: MailRule) -> some View {
        let label = RuleRow(rule: rule, account: account)
        Group {
            if let form = SimpleRule(rule) {
                NavigationLink {
                    RuleEditor(account: account, form: form, isNew: false) { edited in
                        await saveEdit(edited, of: rule)
                    }
                } label: {
                    label
                }
            } else {
                label
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                delete(rule)
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
        .swipeActions(edge: .leading) {
            Button {
                setEnabled(rule, !rule.isEnabled)
            } label: {
                Label(rule.isEnabled ? String(localized: "停用") : String(localized: "启用"), systemImage: rule.isEnabled ? "pause" : "play")
            }
            .tint(rule.isEnabled ? .gray : .green)
            .disabled(switchingTo[rule.id] != nil)
        }
    }

    private func load() async {
        let seen = changes
        do {
            var fresh = try await service.mailRules()
            // A change landed while this read was out (and its marker may be
            // gone already): this list may be from before it. Read again.
            guard seen == changes else { return await load() }
            fresh.removeAll { removing.contains($0.id) }
            for index in fresh.indices {
                let id = fresh[index].id
                if let enabled = switchingTo[id] { fresh[index].isEnabled = enabled }
                if let shown = pendingEdits[id] {
                    fresh[index].name = shown.name
                    fresh[index].conditions = shown.conditions
                    fresh[index].actions = shown.actions
                }
            }
            rules = fresh
            // An edit that did not save keeps saying so.
            if unsaved == nil { error = nil }
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Saved on the way back from the editor. The list shows the edit
    /// right away, so opening the rule again starts from it; saves of one
    /// rule go one after another, so an older one cannot land last. If a
    /// save fails, the changes stay here with a retry instead of being lost.
    private func saveEdit(_ form: SimpleRule, of rule: MailRule) async {
        let edited = form.rule(existing: rule, position: rule.position)
        if let index = rules?.firstIndex(where: { $0.id == rule.id }), var shown = rules?[index] {
            shown.name = edited.name
            shown.conditions = edited.conditions
            shown.actions = edited.actions
            rules?[index] = shown
        }
        pendingEdits[rule.id] = edited
        let previous = edits[rule.id]
        let number = (editCount[rule.id] ?? 0) + 1
        editCount[rule.id] = number
        let save = Task {
            await previous?.value
            let isLatest = { editCount[rule.id] == number }
            do {
                try await service.saveMailRule(edited, isNew: false)
                changes += 1
                // Only this rule's failed edit is settled by it.
                if unsaved?.rule.id == rule.id { unsaved = nil }
                // A newer edit still on its way carries this one too; the
                // last save reloads.
                if isLatest() {
                    pendingEdits[rule.id] = nil
                    await load()
                }
            } catch {
                // A newer edit was made from this one and goes next; it
                // reports its own result.
                guard isLatest() else { return }
                Feedback.warning()
                pendingEdits[rule.id] = nil
                let message = String(localized: "“\(RuleText.title(rule, account: account))”的修改没存上：\(error.localizedDescription)")
                await load()
                // A newer edit made while that read was out goes next and
                // reports for itself; this one would show a stale retry.
                guard isLatest() else { return }
                unsaved = UnsavedEdit(rule: rule, form: form)
                self.error = message
            }
        }
        edits[rule.id] = save
        await save.value
    }

    /// One switch per rule at a time, so two quick ones cannot reach the
    /// server in the wrong order.
    private func setEnabled(_ rule: MailRule, _ enabled: Bool) {
        guard switchingTo[rule.id] == nil else { return }
        Feedback.selection()
        if let index = rules?.firstIndex(where: { $0.id == rule.id }) { rules?[index].isEnabled = enabled }
        switchingTo[rule.id] = enabled
        Task {
            do {
                try await service.setMailRule(rule.id, enabled: enabled)
                switchingTo[rule.id] = nil
                changes += 1
            } catch {
                switchingTo[rule.id] = nil
                await reload(after: error)
            }
        }
    }

    /// Gone right away; undoing makes it again.
    private func delete(_ rule: MailRule) {
        rules?.removeAll { $0.id == rule.id }
        removing.insert(rule.id)
        deleted = rule
        undoTimer?.cancel()
        undoTimer = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            deleted = nil
        }
        deletion = Task {
            do {
                try await service.destroyMailRule(rule.id)
                removing.remove(rule.id)
                changes += 1
                return true
            } catch {
                removing.remove(rule.id)
                // The rule is still there: nothing to undo.
                if deleted?.id == rule.id {
                    undoTimer?.cancel()
                    deleted = nil
                }
                await reload(after: error)
                return false
            }
        }
    }

    /// Makes the rule again, once its deletion went through; if the server
    /// kept it, there is nothing to make.
    private func restore(_ rule: MailRule) {
        undoTimer?.cancel()
        deleted = nil
        let deletion = deletion
        Task {
            guard await deletion?.value ?? true else { return }
            do {
                try await service.saveMailRule(rule, isNew: true)
                changes += 1
                await load()
            } catch {
                await reload(after: error)
            }
        }
    }

    /// Shows the server's state again, and keeps saying what went wrong
    /// (a successful reload would clear it).
    private func reload(after failure: Error) async {
        await load()
        error = failure.localizedDescription
    }
}

/// What a rule does, in words. Reads the account's mailboxes, so it runs
/// on the main actor.
@MainActor
enum RuleText {
    static func title(_ rule: MailRule, account: AccountModel) -> String {
        let name = rule.name.trimmingCharacters(in: .whitespaces)
        if !name.isEmpty { return name }
        guard let form = SimpleRule(rule) else { return String(localized: "未命名规则") }
        return test(form)
    }

    static func test(_ form: SimpleRule) -> String {
        let value = form.value.trimmingCharacters(in: .whitespaces)
        return String(localized: "\(field(form.field))\(form.match == .is ? String(localized: "是") : String(localized: "包含"))“\(value)”")
    }

    static func summary(_ rule: MailRule, account: AccountModel) -> String {
        guard let form = SimpleRule(rule) else { return String(localized: "在 Stalwart 网页后台设置的规则，这里只能启用、停用和删除") }
        var actions: [String] = []
        if let id = form.moveTo {
            let title = account.mailbox(id: id).map(MailboxTree.title(for:)) ?? String(localized: "已删除的邮箱")
            actions.append(String(localized: "移到“\(title)”"))
        }
        if form.markRead { actions.append(String(localized: "标为已读")) }
        if form.flag { actions.append(String(localized: "加旗标")) }
        let effect = actions.joined(separator: String(localized: "、"))
        return rule.name.isEmpty ? effect : String(localized: "\(test(form))，\(effect)")
    }

    static func field(_ field: SimpleRule.Field) -> String {
        switch field {
        case .from: return String(localized: "发件人")
        case .recipient: return String(localized: "收件人")
        case .subject: return String(localized: "主题")
        }
    }
}

private struct RuleRow: View {
    let rule: MailRule
    let account: AccountModel

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(RuleText.title(rule, account: account))
                    .lineLimit(1)
                if !rule.isEnabled {
                    Text("已停用")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Text(RuleText.summary(rule, account: account))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .opacity(rule.isEnabled ? 1 : 0.6)
        .accessibilityElement(children: .combine)
    }
}

/// A new rule (in a sheet, with 添加) or one being changed (pushed; saved
/// when leaving, if it still makes sense).
struct RuleEditor: View {
    let account: AccountModel
    @State var form: SimpleRule
    let save: (SimpleRule) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var original: SimpleRule?
    @State private var isSaving = false
    @State private var error: String?
    private let isNew: Bool

    init(account: AccountModel, form: SimpleRule = SimpleRule(), isNew: Bool, save: @escaping (SimpleRule) async throws -> Void) {
        self.account = account
        _form = State(initialValue: form)
        self.isNew = isNew
        self.save = save
    }

    /// Anywhere mail can be filed.
    private var targets: [MailboxNode] {
        account.nodes.filter { $0.mailbox.role != "drafts" && $0.mailbox.role != "sent" }
    }

    var body: some View {
        Form {
            if let error {
                Section {
                    StatusCard(color: .red, title: String(localized: "没能存到服务器"), detail: error)
                }
            }
            Section {
                TextField("名称", text: $form.name, prompt: Text(form.value.isEmpty ? String(localized: "名称（可不填）") : RuleText.test(form)))
            }
            Section("收到的邮件") {
                Picker("如果", selection: $form.field) {
                    ForEach(SimpleRule.Field.allCases, id: \.self) { Text(RuleText.field($0)).tag($0) }
                }
                Picker("条件", selection: $form.match) {
                    Text("包含").tag(SimpleRule.Match.contains)
                    Text("是").tag(SimpleRule.Match.is)
                }
                TextField(
                    "内容", text: $form.value,
                    prompt: Text(form.field == .subject ? String(localized: "发票") : "billing@example.com"))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            Section("就") {
                Picker("移到", selection: $form.moveTo) {
                    Text("不移动").tag(String?.none)
                    ForEach(targets) { node in
                        Text(node.title).tag(String?.some(node.id))
                    }
                }
                Toggle("标为已读", isOn: $form.markRead)
                Toggle("加旗标", isOn: $form.flag)
            }
        }
        .pickerStyle(.menu)
        .navigationTitle(isNew ? String(localized: "添加规则") : String(localized: "编辑规则"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isNew {
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await add() }
                    } label: {
                        if isSaving { ProgressView() } else { Text("添加") }
                    }
                    .disabled(!form.isComplete || isSaving)
                }
            }
        }
        .interactiveDismissDisabled(isSaving)
        .onAppear { if original == nil { original = form } }
        .onDisappear {
            // Changes to an existing rule are saved on the way out; the list
            // reports it if that fails.
            guard !isNew, form != original, form.isComplete else { return }
            let form = form
            Task { try? await save(form) }
        }
    }

    private func add() async {
        isSaving = true
        defer { isSaving = false }
        do {
            try await save(form)
            Feedback.success()
            dismiss()
        } catch {
            Feedback.warning()
            self.error = error.localizedDescription
        }
    }
}

// MARK: App passwords

struct AppPasswordsView: View {
    let service: MailService
    @State private var passwords: [AppPassword]?
    @State private var error: String?
    @State private var creating = false
    @State private var revoking: AppPassword?

    var body: some View {
        List {
            if let error {
                Section {
                    StatusCard(color: .red, title: String(localized: "出错了"), detail: error)
                }
            }
            Section {
                if passwords?.isEmpty == true {
                    Text("还没有应用密码，点右上角的“+”新建。").foregroundStyle(.secondary)
                }
                ForEach(passwords ?? []) { password in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(password.description.isEmpty ? String(localized: "未命名") : password.description)
                        if let created = password.createdAt {
                            Text("创建于 \(MailDateFormatter.listString(for: created))")
                                .font(.footnote)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .swipeActions {
                        Button("撤销", role: .destructive) { revoking = password }
                    }
                }
            } footer: {
                Text("给不能用 Stalwart 登录页的邮件客户端用，比如系统自带的“邮件”。每个设备一个，不用了就撤销。")
            }
        }
        .navigationTitle("应用密码")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    creating = true
                } label: {
                    Label("新建应用密码", systemImage: "plus")
                }
                .disabled(passwords == nil)
            }
        }
        .overlay {
            if passwords == nil && error == nil { ProgressView() }
        }
        .confirmationDialog(
            "撤销后，用这个密码登录的设备会马上断开。", isPresented: Binding { revoking != nil } set: { if !$0 { revoking = nil } },
            titleVisibility: .visible, presenting: revoking
        ) { password in
            Button("撤销“\(password.description)”", role: .destructive) { revoke(password) }
        }
        .sheet(isPresented: $creating, onDismiss: { Task { await load() } }) {
            NewAppPasswordView(service: service)
        }
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        do {
            passwords = try await service.appPasswords()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func revoke(_ password: AppPassword) {
        passwords?.removeAll { $0.id == password.id }
        Task {
            do {
                try await service.revokeAppPassword(password.id)
                Feedback.success()
            } catch {
                // The password is back in the list: say why it is still valid.
                await load()
                self.error = error.localizedDescription
            }
        }
    }
}

/// Names a new app password, then shows it, once.
private struct NewAppPasswordView: View {
    let service: MailService
    @State private var name = ""
    @State private var secret: String?
    @State private var isWorking = false
    @State private var error: String?
    @State private var copied = false
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                if let error {
                    Section {
                        StatusCard(color: .red, title: String(localized: "没能生成"), detail: error)
                    }
                }
                if let secret {
                    Section {
                        Text(secret)
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button {
                            Clipboard.copy(secret, expiresIn: 300)
                            copied = true
                            Feedback.success()
                        } label: {
                            Label(copied ? String(localized: "已拷贝") : String(localized: "拷贝密码"), systemImage: copied ? "checkmark" : "doc.on.doc")
                        }
                    } header: {
                        Text(name)
                    } footer: {
                        Text("这个密码只显示这一次，关掉后就看不到了。在那台设备上用邮箱地址和它登录。")
                    }
                } else {
                    Section {
                        TextField("名称", text: $name, prompt: Text("比如：iPad 上的邮件"))
                            .focused($focused)
                            .submitLabel(.done)
                            .onSubmit { Task { await create() } }
                    } footer: {
                        Text("起个名字，以后好知道是哪台设备在用。")
                    }
                    Section {
                        Button {
                            Task { await create() }
                        } label: {
                            ZStack {
                                Text("生成密码").opacity(isWorking ? 0 : 1)
                                if isWorking { ProgressView().tint(.white) }
                            }
                            .submitLabel()
                        }
                        .prominentGlassButton()
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || isWorking)
                        .frame(maxWidth: .infinity)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                    }
                }
            }
            .navigationTitle("新建应用密码")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { focused = true }
        }
        // The secret comes back once; closing now would lose it.
        .interactiveDismissDisabled(isWorking)
    }

    private func create() async {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            secret = try await service.createAppPassword(named: name).secret
            error = nil
        } catch {
            Feedback.warning()
            self.error = error.localizedDescription
        }
    }
}
