import Foundation
import JMAP
import KeelCore
import Observation

/// The signed-in account, or none.
@Observable
@MainActor
final class AppModel {
    let store: AccountStore
    private(set) var account: AccountModel?

    init() {
        #if DEBUG
        if let launch = UITestLaunch.current {
            store = launch.makeStore()
            if launch.signsIn { Task { await signIn(for: launch) } }
            return
        }
        #endif
        store = AccountStore(directory: AccountStore.defaultDirectory())
        if let config = store.accounts().first {
            account = AccountModel(config: config, store: store)
        }
    }

    func didSignIn(_ config: AccountConfig, credential: Credential) throws {
        try store.save(config, credential: credential)
        account?.stop()
        account = AccountModel(config: config, store: store)
    }

    /// New credentials for the account already here. The account keeps its
    /// id, so its cache and the drafts kept on the device stay.
    func didReauthenticate(_ config: AccountConfig, credential: Credential) throws {
        guard let account else { return try didSignIn(config, credential: credential) }
        var updated = config
        updated.id = account.config.id
        try store.save(updated, credential: credential)
        account.reconnect(with: updated)
    }

    func signOut() {
        guard let account else { return }
        account.stop()
        account.cache.clear()
        try? account.outbox.save([])
        try? store.remove(account.config.id)
        self.account = nil
    }
}
