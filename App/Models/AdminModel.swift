import JMAP
import KeelAdmin
import KeelCore
import Observation

/// The server admin for one account: the schema the screens are drawn
/// from, what the account may do, and names already looked up for ids.
struct UnsavedAdminEdit {
    let viewName: String
    let id: String
    let title: String
    var draft: AdminDraft
    var error: String

    static func key(_ viewName: String, _ id: String) -> String { "\(viewName)#\(id)" }
}

@Observable
@MainActor
final class AdminModel {
    let service: AdminService
    /// For the screens Keel draws natively: the automatic reply, rules and
    /// app passwords.
    let account: AccountModel
    let mail: MailService
    private(set) var access: AdminAccess?
    /// What the signed-in account's rights stand on, kept out of reach.
    private(set) var me: AdminSelf?
    private(set) var error: String?
    private(set) var isLoading = false
    /// `"x:Domain#b"` → `"example.com"`.
    private(set) var labels: [String: String] = [:]
    /// Edits the server did not take after their page was closed, by
    /// `"view#id"`. The list shows them; opening the item sends them again.
    var unsaved: [String: UnsavedAdminEdit] = [:]
    /// The last save of each item, by `"view#id"`. A page opened again (or
    /// a list refreshing its row) waits for it, so it does not read what
    /// was there before.
    var writes: [String: Task<Void, Never>] = [:]

    /// Links Keel has its own screens for.
    static let native: Set<String> = ["VacationResponse", "x:MailRule", "x:AppPassword"]

    init(account: AccountModel, mail: MailService) {
        self.account = account
        self.mail = mail
        service = AdminService(client: mail.client, accountId: mail.accountId)
    }

    var schema: AdminSchema? { access?.schema }

    func load() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            // In Chinese off the main actor: the server only has English.
            async let schema = AdminSchemaStore.shared.schema(using: service.client).inChinese()
            async let account = service.accountInfo()
            async let me = ownAccount()
            let loaded = AdminAccess(schema: try await schema, account: try await account)
            // Before anything shows: nothing is deletable until it is known
            // what the account stands on.
            self.me = await me
            access = loaded
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Not readable (an account that can't list accounts, the recovery
    /// admin): the account itself is still protected.
    private func ownAccount() async -> AdminSelf {
        await AdminSelf.load(accountId: service.accountId, using: service)
    }

    /// Why this item can't be deleted here; nil when it can.
    func protection(_ objectName: String, id: String) -> String? {
        (me ?? AdminSelf(accountId: service.accountId)).protection(objectName, id: id)
    }

    func lockedFields(_ objectName: String, id: String) -> Set<String> {
        (me ?? AdminSelf(accountId: service.accountId)).lockedFields(objectName, id: id)
    }

    // MARK: Names for ids

    /// The property that names an item of a view: its list's label
    /// property, else the first column.
    func labelProperty(for viewName: String) -> String {
        guard let list = schema?.pickerList(for: viewName) else { return "name" }
        return list.labelProperty ?? list.columns.first?.name ?? "name"
    }

    func label(_ viewName: String, id: String) -> String? {
        let objectName = schema?.resolve(viewName)?.objectName ?? viewName
        return labels["\(objectName)#\(id)"]
    }

    /// Looks up names for ids not seen yet. Failures leave the ids showing.
    func lookUpLabels(_ viewName: String, ids: some Sequence<String>) async {
        guard let view = schema?.resolve(viewName) else { return }
        let missing = Set(ids).filter { labels["\(view.objectName)#\($0)"] == nil }
        guard !missing.isEmpty else { return }
        let property = labelProperty(for: viewName)
        guard let items = try? await service.get(view.objectName, ids: Array(missing), properties: [property])
        else { return }
        for item in items {
            guard let id = item["id"]?.stringValue else { continue }
            let value = item[property]
            let text = value?.stringValue ?? value.map { schema?.summary($0, type: .unknown("")) ?? "" } ?? ""
            labels["\(view.objectName)#\(id)"] = text.isEmpty ? id : text
        }
    }

    func remember(_ viewName: String, id: String, label: String) {
        let objectName = schema?.resolve(viewName)?.objectName ?? viewName
        labels["\(objectName)#\(id)"] = label
    }
}
