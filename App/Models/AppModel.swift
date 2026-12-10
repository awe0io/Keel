import Foundation
import JMAP
import KeelCore
import Observation

/// The signed-in accounts and the one on screen. Only the account on screen
/// connects; the others wait with their cache until they are picked.
@Observable
@MainActor
final class AppModel {
    let store: AccountStore
    private(set) var accounts: [AccountModel] = []
    private(set) var currentId: UUID?

    private static let currentKey = "currentAccount"

    init() {
        #if DEBUG
        if let launch = UITestLaunch.current {
            store = launch.makeStore()
            if launch.signsIn { Task { await signIn(for: launch) } }
            return
        }
        #endif
        store = AccountStore(directory: AccountStore.defaultDirectory())
        accounts = store.accounts().map { AccountModel(config: $0, store: store) }
        currentId = UserDefaults.standard.string(forKey: Self.currentKey).flatMap(UUID.init(uuidString:))
    }

    /// The account on screen: the one picked last, or the first.
    var account: AccountModel? {
        accounts.first { $0.config.id == currentId } ?? accounts.first
    }

    func select(_ id: UUID) {
        guard id != account?.config.id, accounts.contains(where: { $0.config.id == id }) else { return }
        // Every window shows the same account: switching now would close a
        // composer that is still sending, in this window or another.
        if let current = account, current.sending > 0 {
            current.toast = Toast(message: "正在发送邮件，发完再切换账号")
            return
        }
        currentId = id
        UserDefaults.standard.set(id.uuidString, forKey: Self.currentKey)
    }

    /// A new account, shown right away. Signing in to one that is already
    /// here only gives it the new credentials.
    func didSignIn(_ config: AccountConfig, credential: Credential) throws {
        if let same = accounts.first(where: { $0.config.isSameAccount(as: config) }) {
            try didReauthenticate(config, credential: credential, id: same.config.id)
            select(same.config.id)
            return
        }
        try store.save(config, credential: credential)
        accounts.append(AccountModel(config: config, store: store))
        select(config.id)
    }

    /// New credentials for an account already here. It keeps its id, so its
    /// cache and the drafts kept on the device stay.
    func didReauthenticate(_ config: AccountConfig, credential: Credential, id: UUID) throws {
        guard let account = accounts.first(where: { $0.config.id == id }) else {
            return try didSignIn(config, credential: credential)
        }
        var updated = config
        updated.id = id
        try store.save(updated, credential: credential)
        account.reconnect(with: updated)
    }

    /// Removes the account and everything kept for it on this device.
    func signOut(_ account: AccountModel) {
        account.stop()
        account.cache.clear()
        try? account.outbox.save([])
        try? store.remove(account.config.id)
        accounts.removeAll { $0 === account }
        if currentId == account.config.id {
            currentId = accounts.first?.config.id
            UserDefaults.standard.set(currentId?.uuidString, forKey: Self.currentKey)
        }
    }
}
