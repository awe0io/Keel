import BackgroundTasks
import Foundation
import JMAP
import KeelCore
import Observation
import UserNotifications

/// The signed-in accounts and the one on screen. Only the account on screen
/// connects; the others wait with their cache until they are picked.
@Observable
@MainActor
final class AppModel {
    let store: AccountStore
    private(set) var accounts: [AccountModel] = []
    private(set) var currentId: UUID?
    /// Set once a user signs in so notification permission is asked after the
    /// inbox appears, never before sign-in.
    private(set) var shouldRequestNotifications = false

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
        // Signed out, but the list could not be written then: finished now,
        // not back as an account that needs signing in.
        var unfinished = Self.unfinishedSignOuts
        for id in unfinished where (try? store.remove(id)) != nil { unfinished.remove(id) }
        Self.unfinishedSignOuts = unfinished
        accounts = store.accounts().filter { !unfinished.contains($0.id) }.map { AccountModel(config: $0, store: store) }
        // Attachments opened last time; nothing is previewing them now.
        Self.removeAttachmentFiles()
        currentId = UserDefaults.standard.string(forKey: Self.currentKey).flatMap(UUID.init(uuidString:))
    }

    private static let unfinishedKey = "unfinishedSignOuts"

    private static var unfinishedSignOuts: Set<UUID> {
        get {
            Set((UserDefaults.standard.stringArray(forKey: unfinishedKey) ?? []).compactMap(UUID.init(uuidString:)))
        }
        set {
            if newValue.isEmpty {
                UserDefaults.standard.removeObject(forKey: unfinishedKey)
            } else {
                UserDefaults.standard.set(newValue.map(\.uuidString), forKey: unfinishedKey)
            }
        }
    }

    /// The server forgets the sign-in too, not just this device. Read
    /// before the keychain item goes; sent on its own, best effort.
    private func revokeTokens(of config: AccountConfig) {
        guard case .oauth(let clientId, let snapshot) = config.auth,
            case .oauth(let tokens)? = try? store.credential(for: config.id)
        else { return }
        let metadata = snapshot.metadata
        Task.detached {
            let client = OAuthClient()
            if let refresh = tokens.refreshToken {
                try? await client.revoke(refresh, hint: "refresh_token", clientId: clientId, metadata: metadata)
            }
            try? await client.revoke(tokens.accessToken, hint: "access_token", clientId: clientId, metadata: metadata)
        }
    }

    private static func removeAttachmentFiles() {
        let temporary = FileManager.default.temporaryDirectory
        let items = (try? FileManager.default.contentsOfDirectory(atPath: temporary.path)) ?? []
        for name in items where name.hasPrefix("Keel-") {
            try? FileManager.default.removeItem(at: temporary.appending(path: name))
        }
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
            current.toast = Toast(message: String(localized: "正在发送邮件，发完再切换账号"), kind: .info)
            return
        }
        currentId = id
        UserDefaults.standard.set(id.uuidString, forKey: Self.currentKey)
    }

    /// A new account, shown right away. Signing in to one that is already
    /// here only gives it the new credentials.
    func didSignIn(_ config: AccountConfig, credential: Credential) throws {
        if let same = accounts.first(where: { $0.config.isSameAccount(as: config) }) {
            // Signed in as an account already here (the browser remembered
            // it, say): it gets the new credentials, but keeps its address,
            // whatever was typed this time.
            var config = config
            config.email = same.config.email
            try didReauthenticate(config, credential: credential, id: same.config.id)
            select(same.config.id)
            same.toast = Toast(message: String(localized: "\(same.config.email) 已经在 Keel 里了，更新了它的登录信息"), kind: .success)
            return
        }
        try store.save(config, credential: credential)
        accounts.append(AccountModel(config: config, store: store))
        #if DEBUG
        if UITestLaunch.current == nil { shouldRequestNotifications = true }
        #else
        shouldRequestNotifications = true
        #endif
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
        // Closed first: nothing it still has under way writes the cache,
        // the drafts or the tokens back after they are cleared.
        account.stop()
        revokeTokens(of: account.config)
        account.cache.clear()
        try? account.outbox.save([])
        do {
            try store.remove(account.config.id)
        } catch {
            Self.unfinishedSignOuts.insert(account.config.id)
        }
        account.forgetStaleDrafts()
        try? FileManager.default.removeItem(at: account.filesDirectory)
        // Attachments and inline images fetched with its credentials.
        URLCache.shared.removeAllCachedResponses()
        RenderCache.shared.removeAll()
        accounts.removeAll { $0 === account }
        if currentId == account.config.id {
            currentId = accounts.first?.config.id
            UserDefaults.standard.set(currentId?.uuidString, forKey: Self.currentKey)
        }
        Task { await syncBadge() }
    }

    /// Asks for notification permission once the signed-in inbox is on screen,
    /// then updates the home-screen unread badge if granted.
    func requestNotificationsAfterSignIn() async {
        guard shouldRequestNotifications else { return }
        shouldRequestNotifications = false
        #if DEBUG
        if UITestLaunch.current != nil { return }
        #endif
        try? await Task.sleep(for: .milliseconds(600))
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        }
        await syncBadge()
    }

    // MARK: Background refresh

    static let refreshTask = "one.darker.keel.refresh"

    /// Asks the system to wake the app in a while. When is the system's
    /// call (how often the app is used, battery); not before 15 minutes.
    static func scheduleBackgroundRefresh() {
        #if DEBUG
        if UITestLaunch.current != nil { return }
        #endif
        let request = BGAppRefreshTaskRequest(identifier: refreshTask)
        request.earliestBeginDate = Date().addingTimeInterval(15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    /// How long a wake waits on the accounts: the system gives about 30
    /// seconds, and what was found has to go out before it is up.
    static let backgroundBudget: Duration = .seconds(20)

    /// Woken in the background: every account's inbox at once, then the
    /// widget, the badge, and a notification for each new unread message.
    /// An account still loading when the budget is up is left for the next
    /// wake, so one stalled server does not hold the others back.
    func refreshInBackground() async {
        Self.scheduleBackgroundRefresh()
        enum Outcome: Sendable {
            case checked(AccountModel, (arrived: [Email], upTo: AccountModel.Watermark?))
            case timeUp
        }
        var arrived: [(AccountModel, Email)] = []
        var checked: [(AccountModel, AccountModel.Watermark?)] = []
        let accounts = accounts
        let budget = Self.backgroundBudget
        await withTaskGroup(of: Outcome.self) { group in
            for account in accounts {
                group.addTask { @MainActor in .checked(account, await account.refreshInBackground()) }
            }
            group.addTask {
                try? await Task.sleep(for: budget)
                return .timeUp
            }
            var waiting = accounts.count
            while waiting > 0, let outcome = await group.next() {
                switch outcome {
                case .checked(let account, let found):
                    arrived += found.arrived.map { (account, $0) }
                    checked.append((account, found.upTo))
                    waiting -= 1
                case .timeUp:
                    waiting = 0
                }
            }
            group.cancelAll()
        }
        if let account { WidgetBridge.publish(account.widgetSnapshot) }
        await syncBadge()
        await notify(arrived)
        // Only now: if the system ends the wake first, the next one tells
        // of the same mail again (under the same ids, so no duplicates).
        for (account, upTo) in checked where isSignedIn(account) { account.markNotified(upTo: upTo) }
    }

    /// Still one of the accounts: not signed out while a wake was busy.
    private func isSignedIn(_ account: AccountModel) -> Bool {
        !account.isClosed && accounts.contains { $0 === account }
    }

    /// One notification a message, newest five; a tap opens it.
    private func notify(_ arrived: [(AccountModel, Email)]) async {
        guard !arrived.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        guard await center.notificationSettings().alertSetting == .enabled else { return }
        // Checked after every wait: a signed-out account's mail stays quiet.
        let newest = arrived.filter { isSignedIn($0.0) }.sorted { $0.1.receivedAt > $1.1.receivedAt }.prefix(5)
        for (account, email) in newest where isSignedIn(account) {
            let content = UNMutableNotificationContent()
            content.title = email.from?.first?.displayName ?? String(localized: "新邮件")
            content.body = email.subject?.isEmpty == false ? email.subject! : (email.preview ?? "")
            if accounts.count > 1 { content.subtitle = account.config.email }
            content.sound = .default
            content.threadIdentifier = account.config.id.uuidString
            content.userInfo = ["link": AppLink.email(account: account.config.id, id: email.id).url.absoluteString]
            let request = UNNotificationRequest(identifier: "mail-\(account.config.id.uuidString)-\(email.id)", content: content, trigger: nil)
            try? await center.add(request)
        }
    }

    /// Keeps the app icon badge in step with inbox unread counts when allowed.
    func syncBadge() async {
        #if DEBUG
        if UITestLaunch.current != nil { return }
        #endif
        guard accounts.isEmpty || accounts.contains(where: { $0.inbox != nil }) else { return }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.badgeSetting == .enabled else { return }
        let unread = accounts.compactMap { $0.inbox?.unreadEmails }.reduce(0, +)
        try? await center.setBadgeCount(unread)
    }
}
