import Foundation
import JMAP
import KeelCore
import Observation

/// A short message at the top of the screen after an action fails.
struct Toast: Identifiable, Equatable {
    /// Red for what went wrong, blue for something to know, green for
    /// what worked (the colours' meaning everywhere in the app).
    enum Kind { case error, info, success }

    let id = UUID()
    let message: String
    var kind: Kind = .error
}

/// Thrown by actions before the account has connected.
struct NotConnected: LocalizedError {
    var errorDescription: String? { String(localized: "还没连上服务器") }
}

struct MessageGone: LocalizedError {
    var errorDescription: String? { String(localized: "这封邮件已经不在了") }
}

struct BodyTooLong: LocalizedError {
    var errorDescription: String? { String(localized: "服务器没有给出完整正文，无法转发") }
}

/// The bar that offers to undo the last move.
struct UndoAction: Identifiable {
    let id = UUID()
    let title: String
    let undo: @MainActor () async -> Void
    /// Runs when the bar goes away without an undo (deferred deletes).
    var commit: (@MainActor () async -> Void)?
}

/// Everything one signed-in account shows: mailboxes, lists, and the actions
/// on them. Actions change the local state first and then the server; a
/// failure puts the old state back and shows a toast.
@Observable
@MainActor
final class AccountModel {
    private(set) var config: AccountConfig
    let store: AccountStore
    let cache: MailCache
    let outbox: DraftOutbox

    private(set) var service: MailService?
    private(set) var mailboxes: [Mailbox] = []
    private(set) var nodes: [MailboxNode] = []
    private(set) var pages: [String: EmailPage] = [:]
    private(set) var loading: Set<String> = []
    private(set) var identities: [Identity] = []
    private(set) var quotas: [Quota] = []
    /// Hidden addresses, lowercased: mail to them is mine, and a reply to
    /// it goes out from them.
    private(set) var hiddenAddresses: Set<String> = []
    /// The automatic reply, rules and app passwords this account can change.
    private(set) var features: ServerFeatures = .none
    /// Signed in with OAuth before Keel asked for Stalwart's own scope: the
    /// token sees mail only. Authorizing again turns the rest on.
    private(set) var needsManagementGrant = false
    /// Whether `needsManagementGrant` has been worked out for this connection.
    private(set) var managementChecked = false
    /// The server's metadata could not be read to work it out: not taken
    /// for "the server has none".
    private(set) var managementCheckFailed = false
    private(set) var lastSync: Date?
    /// Goes up whenever the server says mail changed, so pages that watch
    /// mail of their own (the temporary address's) know to look again.
    private(set) var mailChanges = 0

    /// Shown in place when the server cannot be reached.
    private(set) var connectionError: String?
    /// The stored credentials stopped working; the user has to sign in again.
    private(set) var needsSignIn = false

    /// Drafts written while the server was out of reach, oldest first.
    private(set) var pendingDrafts: [PendingDraft] = []
    /// Threads waiting for the Trash undo bar to expire before final deletion.
    private(set) var pendingDestroyThreads: Set<String> = []
    /// Rows moved out of a list that a read from the server under way must
    /// not bring back.
    private var holds = RowHolds()

    var toast: Toast?
    var undo: UndoAction?
    /// Messages on their way out. Switching accounts waits for them, since
    /// it closes every composer of this account (other iPad windows too).
    private(set) var sending = 0
    /// Whether the account administers its server, as last seen: the
    /// settings show 服务器管理 at once.
    var administersServer: Bool?
    /// An automatic reply the server did not take after its page was
    /// closed. Kept here so it is sent again, not lost.
    var unsavedVacation: VacationResponse?
    /// The last automatic-reply write; the next one, and loading the
    /// reply, wait for it.
    var vacationWrite: Task<Void, Never>?

    /// Mailboxes on screen, refreshed when the server pushes a change. Counted,
    /// since several views (iPad windows) can show the same one.
    private var visibleCounts: [String: Int] = [:]
    private var visible: Set<String> { Set(visibleCounts.keys) }
    private var threadCache: [String: [Email]] = [:]
    private var pushTask: Task<Void, Never>?
    private var connectTask: Task<Void, Never>?
    /// Which `connect()` is current: one replaced by `reconnect(with:)`
    /// leaves the account alone when it finishes.
    private var connectGeneration = 0
    /// The next try after connecting failed (offline at launch, server away).
    private var reconnectTask: Task<Void, Never>?
    private var reconnectDelay: Double = 2
    private var refreshTask: Task<Void, Never>?
    private var networkRefreshTask: Task<Void, Never>?
    private var undoTimer: Task<Void, Never>?
    private var isActive = false
    /// Windows in the foreground (iPad can show several). The push
    /// connection stays up while any of them is.
    private var activeScenes: Set<UUID> = []
    private var isFlushingDrafts = false
    /// Replaced credentials' clients a draft upload or a send may still be
    /// using: closed once none is under way.
    private var retiringClients: [JMAPClient] = []

    private func closeRetiredClientsIfIdle() {
        guard !isFlushingDrafts, sending == 0 else { return }
        let retiring = retiringClients
        retiringClients = []
        for client in retiring { Task { await client.close() } }
    }
    /// Drafts were kept while a flush ran; it goes round once more.
    private var flushAgain = false
    /// The device copy being saved to the server right now, and the sends
    /// of that message waiting for it to land.
    private var uploadingDraft: UUID?
    private var uploadWaiters: [CheckedContinuation<Void, Never>] = []
    /// Device copies whose message is being sent: a flush leaves them to
    /// the send. Saved alongside, the copy would share the message's
    /// Message-ID, and a retry that finds an older version in Sent takes
    /// such copies for earlier tries and drops them, changes and all (#38).
    private var sendingDrafts: [UUID: Int] = [:]
    private var announceAgain = false
    /// A push said emails changed; the next refresh reloads the lists too.
    private var listsChanged = false
    private var pushGeneration = 0
    /// Lists asked to refresh while already loading; they load once more.
    private var reloadAfterLoading: Set<String> = []
    /// Device copies that reached the server, and the draft each became.
    private var uploadedDrafts: [UUID: String] = [:]
    /// Old versions of drafts that a newer save replaced but could not
    /// remove: removed on the next pass, so Drafts does not keep two.
    private var staleDrafts: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: staleDraftsKey) ?? []) }
        set {
            if newValue.isEmpty {
                UserDefaults.standard.removeObject(forKey: staleDraftsKey)
            } else {
                UserDefaults.standard.set(Array(newValue), forKey: staleDraftsKey)
            }
        }
    }
    private var staleDraftsKey: String { "staleDrafts-\(config.id)" }

    init(config: AccountConfig, store: AccountStore) {
        self.config = config
        self.store = store
        cache = MailCache(directory: AccountStore.defaultDirectory(), accountId: config.id)
        outbox = DraftOutbox(directory: AccountStore.defaultDirectory(), accountId: config.id)
        pendingDrafts = outbox.load()
        if let snapshot = cache.load() {
            mailboxes = snapshot.mailboxes
            nodes = MailboxTree.nodes(snapshot.mailboxes)
            pages = snapshot.pages
            lastSync = snapshot.savedAt
            hiddenAddresses = Set(snapshot.hiddenAddresses)
            // The admin row shows with the cached mailboxes, not a beat later.
            features = snapshot.features
            needsManagementGrant = snapshot.needsManagementGrant
        }
    }

    // MARK: Lifecycle

    /// Connects (once) and keeps a push connection while a window is active.
    func setActive(_ active: Bool, scene: UUID) {
        if active {
            activeScenes.insert(scene)
        } else {
            activeScenes.remove(scene)
        }
        let anyActive = !activeScenes.isEmpty
        guard anyActive != isActive else { return }
        isActive = anyActive
        if anyActive {
            // Credentials were rejected: nothing automatic until the user
            // signs in again. Retrying them on every return to the app gets
            // the address banned (docs/STALWART.md), the new sign-in too.
            guard !needsSignIn else { return }
            if service == nil {
                connect()
            } else {
                startPush()
                Task { await refreshAll() }
            }
        } else {
            pushTask?.cancel()
            pushTask = nil
            reconnectTask?.cancel()
            reconnectTask = nil
            noteLeft()
        }
    }

    // MARK: Background refresh

    /// Where notifying got to: the newest time handled, and which messages
    /// at that very second were (another can arrive in the same second).
    struct Watermark: Equatable {
        var date: Date
        var ids: Set<String>

        /// The newest of these messages and those of them at that time.
        init?(_ emails: [Email]) {
            guard let newest = emails.map(\.receivedAt).max() else { return nil }
            date = newest
            ids = Set(emails.filter { $0.receivedAt == newest }.map(\.id))
        }

        init(date: Date, ids: Set<String> = []) {
            self.date = date
            self.ids = ids
        }

        /// Now, to the whole second as the server's times are: mail that
        /// arrives later in this same second still counts as new.
        static var now: Watermark {
            Watermark(date: Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)))
        }

        /// Mail not handled yet: later, or at the same second but not seen.
        func isNew(_ email: Email) -> Bool {
            email.receivedAt > date || (email.receivedAt == date && !ids.contains(email.id))
        }
    }

    /// Woken in the background: the inbox as it is now, and the unread
    /// mail that came since the last look (the last time the app went to
    /// the background, or the last wake), each message on its own, not one
    /// a thread. Nothing the first time. `upTo` is for `markNotified` once
    /// the notifications are out; nil when the check failed.
    func refreshInBackground() async -> (arrived: [Email], upTo: Watermark?) {
        guard !needsSignIn, !isClosed else { return ([], nil) }
        if service == nil {
            connect()
            await connectTask?.value
        } else {
            await refreshMailboxes()
        }
        guard let service, !needsSignIn, let inbox else { return ([], nil) }
        await refreshList(inbox.id)
        let listed = page(inbox.id)?.emails ?? []
        guard let since = notifiedUpTo else { return ([], Watermark(listed) ?? Watermark.now) }
        // From a second before: "after" is strict and times are to the
        // second, so mail in the watermark's own second is asked for too.
        // Unread ones only, so mail read elsewhere meanwhile does not crowd
        // the newest unread out of the twenty.
        guard
            let found = try? await service.emails(
                receivedSince: since.date.addingTimeInterval(-1), in: inbox.id, unreadOnly: true, limit: 20)
        else {
            return ([], nil)
        }
        let arrived = found.filter { !$0.isSeen && since.isNew($0) }
        return (arrived, Watermark(found + listed))
    }

    /// Leaving the app: what is in the inbox now was there to see.
    func noteLeft() {
        guard let inbox else { return }
        markNotified(upTo: Watermark(page(inbox.id)?.emails ?? []) ?? Watermark.now)
    }

    /// Mail up to the watermark has been seen or notified; only what is new
    /// to it counts next time.
    func markNotified(upTo mark: Watermark?) {
        // Signed out: its watermarks are gone and stay gone.
        guard let mark, !isClosed else { return }
        guard let current = notifiedUpTo, mark.date <= current.date else {
            notifiedUpTo = mark
            return
        }
        if mark.date == current.date { notifiedUpTo = Watermark(date: mark.date, ids: current.ids.union(mark.ids)) }
    }

    private var notifiedUpTo: Watermark? {
        get {
            guard let date = UserDefaults.standard.object(forKey: "notifiedUpTo-\(config.id)") as? Date else { return nil }
            let ids = UserDefaults.standard.stringArray(forKey: "notifiedIds-\(config.id)") ?? []
            return Watermark(date: date, ids: Set(ids))
        }
        set {
            UserDefaults.standard.set(newValue?.date, forKey: "notifiedUpTo-\(config.id)")
            UserDefaults.standard.set(newValue.map { Array($0.ids) }, forKey: "notifiedIds-\(config.id)")
        }
    }

    var widgetSnapshot: WidgetSnapshot {
        WidgetSnapshot(
            accountId: config.id, accountEmail: config.email, inbox: inbox, page: inbox.flatMap { page($0.id) })
    }

    func connect() {
        guard connectTask == nil else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        connectGeneration += 1
        let generation = connectGeneration
        connectTask = Task {
            defer { if generation == connectGeneration { connectTask = nil } }
            do {
                let service = try await MailService.connect(config, store: store)
                guard generation == connectGeneration, !Task.isCancelled else { return }
                // Any request finding the credentials rejected stops
                // everything at once, whoever made it.
                let client = ObjectIdentifier(service.client)
                await service.client.whenRejected { [weak self] in
                    await self?.credentialsRejected(by: client)
                }
                self.service = service
                connectionError = nil
                needsSignIn = false
                reconnectDelay = 2
                // From the session already fetched, before the mail: pages
                // that need management know at once. Saved with the cache, so
                // the admin row shows with the cached mailboxes next launch.
                features = await service.serverFeatures()
                // Before the mail: pages that need the grant say so right
                // away instead of "not on this server" for a few seconds.
                await checkManagementGrant()
                // Before the mail: a reply opened meanwhile needs them.
                if features.management, let hidden = try? await service.maskedEmails() {
                    noteHiddenAddresses(hidden)
                }
                await refreshAll()
                // Rejected meanwhile: ask nothing more with these credentials.
                guard !needsSignIn, generation == connectGeneration else { return }
                if isActive { startPush() }
                await refreshAccountDetails()
            } catch JMAPError.unauthorized {
                // Final: retrying wrong credentials gets the address banned.
                guard generation == connectGeneration else { return }
                needsSignIn = true
            } catch let error where error.isCancellation {
                // Nothing failed. Stopped on purpose (the account went
                // away): that's it. Dropped some other way: try again.
                if !Task.isCancelled { scheduleReconnect() }
            } catch {
                guard generation == connectGeneration else { return }
                connectionError = error.localizedDescription
                scheduleReconnect()
            }
        }
    }

    /// The server turned the credentials down. The client sends nothing more
    /// with them; here the loops that would keep asking stop too.
    private func credentialsRejected(by client: ObjectIdentifier) {
        guard let service, ObjectIdentifier(service.client) == client else { return }
        needsSignIn = true
        pushTask?.cancel()
        pushTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
    }

    /// An OAuth token without Stalwart's scope, on a server that grants it.
    /// The session can't say why `urn:stalwart:jmap` is missing, the
    /// server's metadata can.
    /// Nil when the metadata could not be read.
    private func lacksManagementGrant() async -> Bool? {
        guard case .oauth = config.auth, !features.management else { return false }
        guard let metadata = try? await OAuthClient().metadata(for: config.baseURL) else { return nil }
        return metadata.offersManagement
    }

    func checkManagementGrant() async {
        if let lacks = await lacksManagementGrant() {
            needsManagementGrant = lacks
            managementCheckFailed = false
        } else {
            managementCheckFailed = true
        }
        managementChecked = true
    }

    /// Tries again later, backing off, while a window is in the foreground.
    private func scheduleReconnect() {
        guard isActive, reconnectTask == nil else { return }
        let delay = reconnectDelay
        reconnectDelay = min(reconnectDelay * 2, 60)
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.reconnectTask = nil
            if self.isActive, self.service == nil, !self.needsSignIn { self.connect() }
        }
    }

    /// Pull to refresh. Not connected yet (the first tries failed): connect
    /// now, which refreshes everything once it works.
    func pullToRefresh(_ mailboxId: String? = nil) async {
        guard service != nil else {
            guard !needsSignIn else { return }
            reconnectDelay = 2
            connect()
            await connectTask?.value
            return
        }
        if let mailboxId {
            await refreshList(mailboxId)
        } else {
            await refreshMailboxes()
        }
    }

    /// The device regained a network path after being offline: reconnect or
    /// refresh right away instead of waiting out a backoff timer.
    func networkBecameAvailable() {
        guard isActive, !needsSignIn else { return }
        reconnectDelay = 2
        if service == nil {
            // A try still waiting on the dead network would hold the new
            // one back until it times out: started again (#73).
            connectTask?.cancel()
            connectTask = nil
            connect()
        } else if networkRefreshTask == nil {
            startPush()
            networkRefreshTask = Task { [weak self] in
                defer { self?.networkRefreshTask = nil }
                await self?.refreshAll()
            }
        }
    }

    /// Signed in again (same account, new credentials): start over with
    /// them. The cache and the drafts kept on the device stay.
    func reconnect(with config: AccountConfig) {
        self.config = config
        pushTask?.cancel()
        pushTask = nil
        // The old credentials' client stops: nothing still under way on it
        // refreshes or retries with them. A draft upload or a send under way
        // finishes on it first, tidying up included, or the old draft would
        // stay in Drafts and a reply go without its mark.
        if let client = service?.client {
            retiringClients.append(client)
            closeRetiredClientsIfIdle()
        }
        service = nil
        needsSignIn = false
        needsManagementGrant = false
        managementChecked = false
        managementCheckFailed = false
        connectionError = nil
        // A connection still under way uses the old credentials: drop it,
        // or `connect()` would wait on it and keep them.
        connectTask?.cancel()
        connectTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        connect()
    }

    /// Signed out: nothing more is written to the device or sent.
    private(set) var isClosed = false

    /// Identities and storage, read again on each refresh, not only the
    /// first connection; a failed read keeps what was there (#73).
    private func refreshAccountDetails() async {
        guard let service, !needsSignIn else { return }
        if let found = try? await service.identities() { identities = found }
        if let found = try? await service.quotas() { quotas = found }
    }

    /// The temporary mail of this account, one for all its windows.
    func tempMailStore() -> TempMailStore {
        if let tempMail { return tempMail }
        let store = TempMailStore(account: self)
        tempMail = store
        return store
    }

    @ObservationIgnored private var tempMail: TempMailStore?

    func stop() {
        isClosed = true
        // A connection still on its way doesn't come up after this (#73).
        connectGeneration += 1
        // The store holds the account as well: let both go.
        tempMail = nil
        if let client = service?.client { Task { await client.close() } }
        for client in retiringClients { Task { await client.close() } }
        retiringClients = []
        service = nil
        flushAgain = false
        pushTask?.cancel()
        connectTask?.cancel()
        reconnectTask?.cancel()
        refreshTask?.cancel()
        networkRefreshTask?.cancel()
        undoTimer?.cancel()
    }

    private func startPush() {
        pushTask?.cancel()
        guard let service, !needsSignIn else { return }
        pushTask = Task { [weak self] in
            var delay: Double = 2
            var reconnecting = false
            while !Task.isCancelled {
                var opened = false
                do {
                    let stream = try await service.stateChanges()
                    opened = true
                    delay = 2
                    // Back after a drop: catch up on what changed meanwhile,
                    // now that the stream is open, so nothing falls in a gap
                    // between the refresh and the new connection.
                    if reconnecting {
                        reconnecting = false
                        Task { await self?.refreshAll() }
                    }
                    for try await change in stream {
                        self?.handle(change)
                    }
                } catch JMAPError.unauthorized {
                    self?.needsSignIn = true
                    return
                } catch {
                    // Dropped connection: back off and reconnect. If the
                    // stream can't open at all (a proxy that blocks it), poll
                    // instead at the same pace, so new mail still shows.
                    if !opened, reconnecting { Task { await self?.refreshAll() } }
                }
                try? await Task.sleep(for: .seconds(delay))
                delay = min(delay * 2, 60)
                // A refresh meanwhile found the credentials rejected.
                guard !Task.isCancelled, self?.needsSignIn == false else { return }
                reconnecting = true
            }
        }
    }

    private func handle(_ change: StateChange) {
        guard let service, let types = change.changed[service.accountId] else { return }
        let mailboxChanged = types["Mailbox"] != nil
        let emailChanged = types["Email"] != nil || types["Thread"] != nil
        guard mailboxChanged || emailChanged else { return }
        if emailChanged {
            threadCache.removeAll()
            listsChanged = true
            mailChanges += 1
        }
        // Pushes come in bursts: wait for a quiet moment, then refresh once
        // for everything that changed in between. Not cancelled midway, so a
        // half-done refresh never shows up as a connection error.
        pushGeneration += 1
        let generation = pushGeneration
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, generation == self.pushGeneration else { return }
            let lists = self.listsChanged
            self.listsChanged = false
            await self.refreshMailboxes()
            if lists {
                for id in self.visible { await self.refreshList(id) }
            }
        }
    }

    func refreshAll() async {
        // Pushes missed while away (no push, or reconnecting) may have
        // changed any conversation.
        threadCache.removeAll()
        await flushDrafts(announce: false)
        await refreshMailboxes()
        await refreshAccountDetails()
        for id in visible {
            guard !needsSignIn else { return }
            await refreshList(id)
        }
        // Pages that keep their own lists (temporary mail) look again too.
        mailChanges += 1
    }

    // MARK: Mailboxes

    var inbox: Mailbox? { mailbox(role: .inbox) }

    func mailbox(role: MailboxRole) -> Mailbox? {
        mailboxes.first { $0.role == role.rawValue }
    }

    func mailbox(id: String?) -> Mailbox? {
        guard let id else { return nil }
        return mailboxes.first { $0.id == id }
    }

    func refreshMailboxes() async {
        guard let service else { return }
        do {
            mailboxes = try await service.fetchMailboxes()
            nodes = MailboxTree.nodes(mailboxes)
            lastSync = Date()
            connectionError = nil
            persist()
        } catch {
            handleBackground(error)
        }
    }

    // MARK: Lists

    func page(_ mailboxId: String) -> EmailPage? { pages[mailboxId] }

    func isLoading(_ mailboxId: String) -> Bool { loading.contains(mailboxId) }

    func beginShowing(_ mailboxId: String) {
        visibleCounts[mailboxId, default: 0] += 1
    }

    func endShowing(_ mailboxId: String) {
        guard let count = visibleCounts[mailboxId] else { return }
        visibleCounts[mailboxId] = count > 1 ? count - 1 : nil
    }

    func refreshList(_ mailboxId: String) async {
        guard let service else { return }
        // Already loading: load once more afterwards, so a change pushed in
        // the meantime still shows up.
        guard !loading.contains(mailboxId) else {
            reloadAfterLoading.insert(mailboxId)
            return
        }
        loading.insert(mailboxId)
        defer { loading.remove(mailboxId) }
        repeat {
            reloadAfterLoading.remove(mailboxId)
            let loaded = pages[mailboxId]?.emails.count ?? 0
            let read = holds.beginRead()
            defer { holds.endRead(read) }
            do {
                let fetched = try await service.emails(in: mailboxId, limit: max(50, min(loaded, 200)))
                pages[mailboxId] = withoutPending(holds.finish(fetched, in: mailboxId, read: read), in: mailboxId)
                lastSync = Date()
                // The server answered: an earlier failure is over.
                connectionError = nil
                persist()
            } catch {
                handleBackground(error)
                return
            }
        } while reloadAfterLoading.contains(mailboxId)
    }

    func loadMore(_ mailboxId: String) async {
        guard let service, let current = pages[mailboxId], current.hasMore, !loading.contains(mailboxId) else { return }
        loading.insert(mailboxId)
        defer { loading.remove(mailboxId) }
        let read = holds.beginRead()
        defer { holds.endRead(read) }
        do {
            let fetched = try await service.emails(in: mailboxId, position: current.emails.count)
            let next = withoutPending(holds.finish(fetched, in: mailboxId, read: read), in: mailboxId)
            // Onto the list as it is now: rows changed or taken out while
            // this page loaded stay that way. A row stands for a thread.
            var merged = pages[mailboxId] ?? current
            let known = Set(merged.emails.map(\.threadId))
            let added = next.emails.filter { !known.contains($0.threadId) }
            merged.emails += added
            merged.threadCounts.merge(next.threadCounts) { _, new in new }
            // A page that brings nothing new ends it here: asking again
            // from the same place would spin at the bottom for good (#73).
            merged.total = added.isEmpty ? merged.position + merged.emails.count : next.total
            pages[mailboxId] = merged
        } catch {
            handleBackground(error)
        }
        if reloadAfterLoading.contains(mailboxId) {
            loading.remove(mailboxId)
            await refreshList(mailboxId)
        }
    }

    /// Mail sent to any of these addresses since a moment, newest first. Everything
    /// received since is read page by page (up to 500) and matched here: a
    /// code can arrive after plenty of other mail. Not what is in the trash:
    /// deleted from there, it is gone from here too.
    /// `scanning`: how many of the newest mails since `date` are looked
    /// through. The list shows what the first 500 hold; clearing an
    /// address away looks through all of them, or its older mail would stay.
    func emails(to addresses: [String], since date: Date, scanning: Int = 500) async throws -> [Email] {
        guard let service, !needsSignIn else { throw NotConnected() }
        let trash = mailbox(role: .trash)?.id
        // Only mail that came in: not a draft or the sent copy of a message
        // written to the address (a reply from it), which clearing it away
        // must not take with it (#73).
        let outgoing = [mailbox(role: .drafts)?.id, mailbox(role: .sent)?.id].compactMap { $0 }
        var found: [Email] = []
        var position = 0
        let pageSize = 100
        do {
            while position < scanning {
                // A minute's grace for the server's clock and this one disagreeing.
                let page = try await service.emails(
                    receivedSince: date.addingTimeInterval(-60), position: position, limit: pageSize)
                found += page.filter { email in
                    addresses.contains { TempMail.isAddressed(email, to: $0) }
                        && !(trash.map { email.isIn($0) } ?? false)
                        && !outgoing.contains(where: email.isIn) && email.keywords["$draft"] != true
                }
                if page.count < pageSize { break }
                position += pageSize
            }
        } catch JMAPError.unauthorized {
            // Stop here, as every other request does: asking again with
            // rejected credentials gets the address banned.
            needsSignIn = true
            throw JMAPError.unauthorized
        }
        return await filedAway(found, service: service)
    }

    /// Mail to the temporary addresses leaves the inbox for a folder of
    /// its own: sign-up codes don't crowd out real mail. Left where it is
    /// when that fails; the next look tries again.
    private func filedAway(_ found: [Email], service: MailService) async -> [Email] {
        guard let inbox = mailbox(role: .inbox)?.id else { return found }
        let ids = Set(found.filter { $0.isIn(inbox) }.map(\.id))
        guard !ids.isEmpty, let folder = try? await service.temporaryMailbox(),
            (try? await service.move(Array(ids), from: inbox, to: folder.id)) != nil
        else { return found }
        await refreshMailboxes()
        if visible.contains(inbox) { await refreshList(inbox) }
        return found.map { email in
            guard ids.contains(email.id) else { return email }
            var moved = email
            moved.mailboxIds[inbox] = nil
            moved.mailboxIds[folder.id] = true
            return moved
        }
    }

    /// The mail of temporary addresses that are gone goes to the trash
    /// with them.
    func trashMail(_ emails: [Email]) async throws {
        guard !emails.isEmpty else { return }
        guard let service, !needsSignIn else { throw NotConnected() }
        do {
            _ = try await service.trash(emails.map(\.id), from: nil)
        } catch {
            noteFailure(error)
            throw error
        }
    }

    /// For requests made outside this model (the temporary addresses'):
    /// a rejection stops everything, as one here does, before asking again
    /// with rejected credentials gets the address banned.
    func noteFailure(_ error: Error) {
        if case JMAPError.unauthorized = error { needsSignIn = true }
    }

    /// The code in an email's whole text, for one whose preview cut it off.
    /// Throws when the mail couldn't be read, so it can be tried again;
    /// nil means it was read and holds no code.
    func verificationCode(inBodyOf email: Email) async throws -> String? {
        guard let service, !needsSignIn else { throw NotConnected() }
        let fetched: Email?
        do {
            fetched = try await service.email(email.id)
        } catch JMAPError.unauthorized {
            // As in emails(to:since:): no more asking with rejected credentials.
            needsSignIn = true
            throw JMAPError.unauthorized
        }
        // Gone from the server: nothing more to read in it.
        guard let full = fetched else { return nil }
        // The plain part may only say "open the HTML": both, as the Node
        // service reads them (#73).
        return VerificationCode.find(subject: full.subject, text: ReplyComposer.plainText(of: full))
            ?? VerificationCode.find(subject: full.subject, text: ReplyComposer.htmlText(of: full))
    }

    func search(_ text: String, position: Int = 0) async throws -> EmailPage {
        guard let service else { throw NotConnected() }
        let found = try await service.search(text, in: nil, position: position)
        return withoutPending(found, in: nil)
    }

    /// Without threads being deleted for good from Trash (waiting for the
    /// undo bar to go): in Trash, or in results from every mailbox
    /// (`mailboxId` nil) where the row is in Trash. Their mail elsewhere stays.
    private func withoutPending(_ page: EmailPage, in mailboxId: String?) -> EmailPage {
        guard !pendingDestroyThreads.isEmpty, let trash = mailbox(role: .trash)?.id else { return page }
        if let mailboxId, mailboxId != trash { return page }
        var page = page
        let before = page.emails.count
        page.emails.removeAll { pendingDestroyThreads.contains($0.threadId) && (mailboxId != nil || $0.isIn(trash)) }
        let removed = before - page.emails.count
        if removed > 0 { page.total = page.total.map { max(0, $0 - removed) } }
        return page
    }

    /// A filtered page of one mailbox from the server, falling back to what
    /// is cached on this device when offline.
    func filteredEmails(
        in mailboxId: String, filter: MailFilter, position: Int = 0, limit: Int = 50
    ) async throws -> EmailPage {
        if let service {
            let read = holds.beginRead()
            defer { holds.endRead(read) }
            do {
                let found = try await service.emails(in: mailboxId, filter: filter, position: position, limit: limit)
                return withoutPending(holds.filter(found, in: mailboxId, read: read), in: mailboxId)
            } catch let error where error.isCancellation {
                throw error
            } catch JMAPError.unauthorized {
                throw JMAPError.unauthorized
            } catch {
                guard position == 0, pages[mailboxId] != nil else { throw error }
                handleBackground(error)
            }
        }
        let cached = (pages[mailboxId]?.emails ?? []).filter {
            !(pendingDestroyThreads.contains($0.threadId) && mailboxId == mailbox(role: .trash)?.id)
                && filter.matches($0)
        }
        let slice = position < cached.count ? Array(cached.dropFirst(position).prefix(limit)) : []
        let counts = pages[mailboxId]?.threadCounts ?? [:]
        return EmailPage(emails: slice, threadCounts: counts, position: position, total: cached.count, queryState: nil)
    }

    func containsThread(_ threadId: String, in mailboxId: String) async throws -> Bool {
        guard let service else { throw NotConnected() }
        let ids = try await service.emailIds(inThread: threadId, mailbox: mailboxId)
        return !ids.isEmpty
    }

    // MARK: Reading

    func thread(_ threadId: String) async throws -> [Email] {
        if let cached = threadCache[threadId] { return cached }
        guard let service else { throw NotConnected() }
        let emails = try await service.thread(threadId)
        // A thread holds whole emails: only the last few opened are kept.
        if threadCache.count >= 50 { threadCache.removeAll() }
        threadCache[threadId] = emails
        return emails
    }

    /// One email with its body, for opening a draft in the composer.
    func fullEmail(_ id: String) async throws -> Email? {
        guard let service else { throw NotConnected() }
        return try await service.email(id, completeBodies: true)
    }

    /// One message from the server, waiting for the connection when it is
    /// still being made (a notification tapped at launch). Nil when it is gone.
    func fetchEmail(_ id: String) async -> Email? {
        if service == nil { await connectTask?.value }
        guard let service, !needsSignIn else { return nil }
        return try? await service.email(id)
    }

    /// The largest attachment the server takes.
    func uploadLimit() async throws -> Int {
        guard let service, !needsSignIn else { throw NotConnected() }
        return await service.uploadLimit()
    }

    func upload(_ data: Data, name: String, type: String) async throws -> EmailBodyPart {
        guard let service, !needsSignIn else { throw NotConnected() }
        do {
            return try await service.upload(data, name: name, type: type)
        } catch {
            noteFailure(error)
            throw error
        }
    }

    func blob(id: String, name: String, type: String) async throws -> Data {
        guard let service else { throw NotConnected() }
        return try await service.blob(id: id, name: name, type: type)
    }

    /// Writes an attachment to a temporary file for Quick Look.
    func file(for part: EmailBodyPart) async throws -> URL {
        guard let service else { throw NotConnected() }
        let data = try await service.blob(part)
        guard !isClosed else { throw NotConnected() }
        let directory = filesDirectory.appending(path: part.blobId ?? UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: Self.safeFileName(part.name))
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return url
    }

    /// Where this account's attachments are written for Quick Look; removed
    /// when it signs out.
    var filesDirectory: URL {
        FileManager.default.temporaryDirectory.appending(path: "Keel-\(config.id.uuidString)", directoryHint: .isDirectory)
    }

    /// One path component: no slashes, never "." or "..".
    static func safeFileName(_ name: String?) -> String {
        let cleaned = (name ?? "").replacingOccurrences(of: "/", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty || cleaned.allSatisfy({ $0 == "." }) ? String(localized: "附件") : cleaned
    }

    // MARK: Actions

    /// Marks emails read or unread. `ids` are the emails, `rowId` the list row.
    /// False when not connected: nothing changes, and the user is told.
    @discardableResult
    func setSeen(_ seen: Bool, threadOf email: Email, in mailboxId: String?) -> Bool {
        guard canChange() else { return false }
        let before = rows(ofThread: email.threadId)
        // Read: the whole thread. Unread: only the newest here, as a reminder
        // to come back, not every copy in every folder.
        if seen {
            updateRows(threadId: email.threadId) { $0.keywords[Keyword.seen] = true }
        } else {
            updateRows(threadId: email.threadId) { if $0.id == email.id { $0.keywords[Keyword.seen] = nil } }
        }
        threadCache[email.threadId] = nil
        adjustUnread(mailboxId, by: seen ? -1 : 1)
        perform(failure: String(localized: "没能标记"), revert: { [weak self] in
            self?.restore(before, thread: email.threadId)
            self?.adjustUnread(mailboxId, by: seen ? 1 : -1)
        }) { service in
            let ids = seen ? try await service.emailIds(inThread: email.threadId, mailbox: nil) : [email.id]
            try await service.setKeyword(Keyword.seen, to: seen, on: ids)
        }
        return true
    }

    /// Marks just these emails read, quietly (opening a thread).
    func markRead(_ emails: [Email]) {
        let unread = emails.filter { !$0.isSeen }
        // Offline: stays unread, and opening it again once connected marks it.
        guard !unread.isEmpty, service != nil else { return }
        let threads = Set(unread.map(\.threadId))
        let before = threads.map { (thread: $0, rows: rows(ofThread: $0)) }
        for email in unread {
            updateRows(threadId: email.threadId) { $0.keywords[Keyword.seen] = true }
        }
        perform(failure: nil, revert: { [weak self] in
            for item in before { self?.restore(item.rows, thread: item.thread) }
        }) { service in
            try await service.setKeyword(Keyword.seen, to: true, on: unread.map(\.id))
        }
    }

    /// False when not connected: nothing changes, and the user is told.
    @discardableResult
    func setFlagged(_ flagged: Bool, _ email: Email) -> Bool {
        guard canChange() else { return false }
        let before = rows(ofThread: email.threadId)
        updateRows(threadId: email.threadId) { $0.keywords[Keyword.flagged] = flagged ? true : nil }
        threadCache[email.threadId] = nil
        perform(failure: flagged ? String(localized: "没能加旗标") : String(localized: "没能取消旗标"), revert: { [weak self] in
            self?.restore(before, thread: email.threadId)
        }) { service in
            // Taken off every email of the thread: the flag may be on an
            // older one (the row a "flagged" filter showed).
            let ids = flagged ? [email.id] : try await service.emailIds(inThread: email.threadId, mailbox: nil)
            try await service.setKeyword(Keyword.flagged, to: flagged, on: ids)
        }
        return true
    }

    @discardableResult
    func archive(_ email: Email, from mailboxId: String) -> Task<Void, Never>? {
        moveRow(email, from: mailboxId, to: mailbox(role: .archive)?.id, title: String(localized: "已归档")) { service, ids, source in
            try await service.archive(ids, from: source)
        }
    }

    /// Nil when deleting from Trash: that waits for the undo bar to go.
    @discardableResult
    func trash(_ email: Email, from mailboxId: String) -> Task<Void, Never>? {
        if mailbox(id: mailboxId)?.role == MailboxRole.trash.rawValue {
            deleteForever(email, from: mailboxId)
            return nil
        }
        // Only ever moved here: deleting for good is the Trash list's
        // own, behind the undo bar.
        return moveRow(email, from: mailboxId, to: mailbox(role: .trash)?.id, title: String(localized: "已移到废纸篓")) {
            service, ids, source in
            try await service.moveToTrash(ids, from: source)
        }
    }

    @discardableResult
    func markJunk(_ email: Email, from mailboxId: String) -> Task<Void, Never>? {
        moveRow(
            email, from: mailboxId, to: mailbox(role: .junk)?.id, title: String(localized: "已标记为垃圾邮件"),
            restoring: [Keyword.junk, Keyword.notJunk]
        ) { service, ids, source in
            try await service.markJunk(ids, from: source)
        }
    }

    @discardableResult
    func markNotJunk(_ email: Email, from mailboxId: String) -> Task<Void, Never>? {
        moveRow(
            email, from: mailboxId, to: inbox?.id, title: String(localized: "已移回收件箱"), restoring: [Keyword.junk, Keyword.notJunk]
        ) { service, ids, source in
            try await service.markNotJunk(ids, from: source)
        }
    }

    @discardableResult
    func move(_ email: Email, from mailboxId: String, to target: Mailbox) -> Task<Void, Never>? {
        moveRow(email, from: mailboxId, to: target.id, title: String(localized: "已移到“\(MailboxTree.title(for: target))”")) {
            service, ids, source in
            try await service.move(ids, from: source, to: target.id)
            return target.id
        }
    }

    /// The mailbox an email is best shown under: not Sent or Drafts when
    /// it is anywhere else too.
    func home(of email: Email) -> String? {
        let places = email.mailboxIds.filter(\.value).map(\.key).sorted()
        return places.first { !sideMailboxes.contains($0) } ?? places.first
    }

    /// Sent and Drafts: where a conversation's own copies live.
    private var sideMailboxes: Set<String> {
        Set([MailboxRole.sent, .drafts].compactMap { mailbox(role: $0)?.id })
    }

    /// Removes the row now, moves the thread's emails on the server, and
    /// offers to move them back. The task ends once the server has it.
    /// `destination`: where they go, when known up front. `restoring`:
    /// keywords the move changes, put back as they were by an undo.
    /// The action gets the emails and the mailbox they really leave, which
    /// is the list's unless the row was out of date.
    private func moveRow(
        _ email: Email, from mailboxId: String, to destination: String?, title: String,
        restoring keywords: [String] = [],
        action: @escaping (MailService, [String], String) async throws -> String
    ) -> Task<Void, Never>? {
        guard canChange(), let service else { return nil }
        let threadId = email.threadId
        let avoiding = sideMailboxes
        holds.hold(threadId, in: mailboxId)
        let restore = removeRow(email, from: mailboxId)
        return Task {
            do {
                let thread = try await service.emailsToMove(inThread: threadId, mailbox: nil)
                guard
                    let source = MailService.moveSource(
                        listed: mailboxId, row: email.id, thread: thread, destination: destination, avoiding: avoiding)
                else {
                    // Gone, or already where it was going: nothing to move.
                    // The lists catch up; a mail that is gone says so.
                    holds.release(threadId, in: mailboxId)
                    if !thread.contains(where: { $0.id == email.id }) { show(MessageGone()) }
                    await refreshAfterMove(threadId, lists: [mailboxId])
                    return
                }
                let moved = thread.filter { $0.isIn(source) }
                let target = try await action(service, moved.map(\.id), source)
                holds.settle(threadId, in: mailboxId)
                Feedback.success()
                offerUndo(title) { [weak self] in
                    // Back once the server has it, so a read under way
                    // meanwhile does not take the row out again.
                    do {
                        try await service.moveBack(moved, from: target, to: source, keywords: keywords)
                        self?.holds.release(threadId, in: mailboxId)
                        // Back in this list only if it came from it; an
                        // out-of-date row goes back where it really was.
                        if source == mailboxId { restore() }
                    } catch {
                        self?.show(error)
                    }
                    await self?.refreshAfterMove(threadId, lists: [mailboxId, source, target])
                }
                await refreshAfterMove(threadId, lists: [mailboxId, source, target])
            } catch {
                holds.release(threadId, in: mailboxId)
                restore()
                show(error)
            }
        }
    }

    /// After mail moved here: the lists on screen it left or reached show
    /// it now, without waiting for a push (which a proxy may hold back,
    /// or which never comes while it reconnects). A list opened while the
    /// move was under way read too early. Pages with lists of their own
    /// (the temporary mail) look again too.
    private func refreshAfterMove(_ threadId: String, lists: [String]) async {
        threadCache[threadId] = nil
        mailChanges += 1
        await refreshMailboxes()
        var seen: Set<String> = []
        for id in lists where seen.insert(id).inserted && visible.contains(id) {
            await refreshList(id)
        }
    }

    /// Deleting from Trash is final, so it waits until the undo bar is gone.
    private func deleteForever(_ email: Email, from mailboxId: String) {
        guard canChange(), let service else { return }
        let threadId = email.threadId
        pendingDestroyThreads.insert(threadId)
        let restore = removeRow(email, from: mailboxId)
        // What was in Trash when it was deleted: mail of the thread moved
        // there while the undo bar waits is not taken with it (#73).
        let chosen = Task { try await service.emailIds(inThread: threadId, mailbox: mailboxId) }
        offerUndo(
            String(localized: "已删除"),
            undo: { [weak self] in
                self?.pendingDestroyThreads.remove(threadId)
                restore()
            },
            commit: { [weak self] in
                defer { self?.pendingDestroyThreads.remove(threadId) }
                do {
                    let then = Set(try await chosen.value)
                    let ids = try await service.emailIds(inThread: threadId, mailbox: mailboxId)
                        .filter { then.contains($0) }
                    // None left in Trash (put back elsewhere meanwhile): nothing
                    // is deleted; the row was out of date.
                    if ids.isEmpty {
                        await self?.refreshList(mailboxId)
                        return
                    }
                    try await service.destroy(ids)
                    await self?.refreshAfterMove(threadId, lists: [mailboxId])
                } catch {
                    restore()
                    self?.show(error)
                }
            })
    }

    private func offerUndo(
        _ title: String, undo: @escaping @MainActor () async -> Void, commit: (@MainActor () async -> Void)? = nil
    ) {
        let previous = self.undo
        undoTimer?.cancel()
        if let commit = previous?.commit { Task { await commit() } }
        let action = UndoAction(title: title, undo: undo, commit: commit)
        self.undo = action
        undoTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self, self.undo?.id == action.id else { return }
            self.undo = nil
            await action.commit?()
        }
    }

    func performUndo() {
        guard let action = undo else { return }
        undoTimer?.cancel()
        undo = nil
        Task { await action.undo() }
    }

    func dismissUndo() {
        guard let action = undo else { return }
        undoTimer?.cancel()
        undo = nil
        Task { await action.commit?() }
    }

    // MARK: Sending

    var defaultIdentity: Identity? {
        identities.first { $0.email.caseInsensitiveCompare(config.email) == .orderedSame } ?? identities.first
    }

    var myAddresses: Set<String> {
        Set([config.email.lowercased()] + identities.map { $0.email.lowercased() }).union(hiddenAddresses)
    }

    /// Records the account's hidden addresses (temporary ones too) as the
    /// server listed them. Kept once seen, even after one is deleted: a
    /// reply to old mail sent to it should still not show the real address.
    func noteHiddenAddresses(_ list: [MaskedEmail]) {
        let seen = Set(list.map { $0.email.lowercased() })
        guard !seen.isSubset(of: hiddenAddresses) else { return }
        hiddenAddresses.formUnion(seen)
        persist()
    }

    func newMessage() -> OutgoingMessage {
        let identity = defaultIdentity
        return OutgoingMessage(
            identityId: identity?.id,
            from: identity?.address ?? EmailAddress(name: config.displayName, email: config.email))
    }

    func reply(_ kind: ReplyKind, to email: Email) -> OutgoingMessage {
        var message = ReplyComposer.draft(
            kind, to: email, from: defaultIdentity, myAddresses: myAddresses, hidden: hiddenAddresses, locale: .current)
        if message.from.email.isEmpty {
            message.from = EmailAddress(name: config.displayName, email: config.email)
        }
        return message
    }

    /// A reply or forward built from the whole body. The reader's copy is
    /// cut at 1 MB, and a forward made from it would send only that part.
    func replyWithFullBody(_ kind: ReplyKind, to email: Email) async throws -> OutgoingMessage {
        guard email.hasTruncatedBody else { return reply(kind, to: email) }
        guard let full = try await fullEmail(email.id) else { throw MessageGone() }
        // A quote can be cut short; a forward cannot.
        if kind == .forward, full.hasTruncatedBody { throw BodyTooLong() }
        return reply(kind, to: full)
    }

    /// A saved draft as a message to keep writing.
    func resume(_ draft: Email) -> OutgoingMessage {
        var message = ReplyComposer.resume(draft, identities: identities)
        // Opened as a new draft beside the full one (the server cut its
        // text): a send must not take the full one for an earlier try.
        if draft.hasTruncatedBody { message.messageId = nil }
        if message.from.email.isEmpty {
            message.from = defaultIdentity?.address ?? EmailAddress(name: config.displayName, email: config.email)
            message.identityId = defaultIdentity?.id
        }
        return message
    }

    /// `draftId` is the server draft the composer opened, `pendingId` the
    /// device copy it came from, if any. `mayHaveSent`: an earlier try of
    /// this message may have gone out.
    @discardableResult
    func send(
        _ message: OutgoingMessage, replacingDraft draftId: String?, pending pendingId: UUID?, mayHaveSent: Bool
    ) async throws -> MailService.SendOutcome {
        guard service != nil else { throw NotConnected() }
        sending += 1
        defer {
            sending -= 1
            closeRetiredClientsIfIdle()
        }
        if let pendingId {
            // Counted: two windows can send the same device copy.
            sendingDrafts[pendingId, default: 0] += 1
        }
        defer {
            if let pendingId {
                let left = (sendingDrafts[pendingId] ?? 1) - 1
                sendingDrafts[pendingId] = left > 0 ? left : nil
                // Not sent and not settled: the device copy goes up as usual.
                if left <= 0, !isClosed, pendingDrafts.contains(where: { $0.id == pendingId }) {
                    Task { await flushDrafts(announce: false) }
                }
            }
        }
        if let pendingId {
            // Its device copy on its way to Drafts: wait for it to land,
            // so the send replaces that copy instead of racing it (#38).
            while uploadingDraft == pendingId {
                await withCheckedContinuation { uploadWaiters.append($0) }
            }
        }
        // Signed out or signed in again while it waited: not with the old
        // client.
        guard !isClosed, let service else { throw NotConnected() }
        let replaced = serverDraftId(draftId, pending: pendingId)
        let outcome: MailService.SendOutcome
        do {
            outcome = try await service.send(message, replacingDraft: replaced, mayHaveSent: mayHaveSent)
        } catch MailError.notSubmitted(let reason, let saved?, let unconfirmed) {
            // Saved to Drafts but not sent: that copy is the one to replace
            // from now on.
            settleDeviceCopy(pendingId, replaced: replaced, now: saved)
            throw MailError.notSubmitted(reason: reason, draftId: saved, unconfirmed: unconfirmed)
        }
        // An earlier version went out, not this one: the composer says so,
        // and the copies holding the changes stay until it is sent or saved.
        if outcome != .alreadySent(asWritten: false) {
            settleDeviceCopy(pendingId, replaced: replaced, now: nil)
            Feedback.success()
        }
        threadCache.removeAll()
        Task { await refreshAll() }
        return outcome
    }

    // MARK: Drafts

    /// Leaving the composer: the draft goes to the device first, then to
    /// the server, so nothing typed is lost when the server is out of reach.
    func keepDraft(
        _ message: OutgoingMessage, replacing draftId: String?, pending pendingId: UUID?, announce: Bool = true
    ) {
        guard !isClosed else { return }
        let draft = PendingDraft(
            id: pendingId ?? UUID(), message: message, replacing: serverDraftId(draftId, pending: pendingId))
        pendingDrafts.removeAll { $0.id == draft.id }
        pendingDrafts.append(draft)
        persistDrafts()
        Task { await flushDrafts(announce: announce) }
    }

    /// The server draft a composer replaces: the one it opened, unless its
    /// device copy has been saved to the server since.
    func serverDraftId(_ draftId: String?, pending pendingId: UUID?) -> String? {
        pendingId.flatMap { uploadedDrafts[$0] } ?? draftId
    }

    /// The composer's message reached the server, sent or saved as `newer`:
    /// its device copy is out of date, and so is a copy of that saved while
    /// the message was on its way.
    private func settleDeviceCopy(_ pendingId: UUID?, replaced: String?, now newer: String?) {
        guard let pendingId else { return }
        discardPendingDraft(pendingId)
        if let uploaded = uploadedDrafts[pendingId], uploaded != replaced, let service {
            Task { try? await service.destroy([uploaded]) }
        }
        uploadedDrafts[pendingId] = newer
    }

    /// Drops a draft kept on the device: it was sent, or emptied.
    func discardPendingDraft(_ id: UUID?) {
        guard let id, pendingDrafts.contains(where: { $0.id == id }) else { return }
        pendingDrafts.removeAll { $0.id == id }
        persistDrafts()
    }

    /// Saves the drafts kept on the device to the server, oldest first.
    func flushDrafts(announce: Bool) async {
        guard !isClosed else { return }
        await removeStaleDrafts()
        guard !pendingDrafts.isEmpty else { return }
        guard !isFlushingDrafts else {
            // The pass under way goes round once more when it is done.
            flushAgain = true
            announceAgain = announceAgain || announce
            return
        }
        guard let service else {
            if announce { toast = Toast(message: Self.keptOnDevice, kind: .info) }
            return
        }
        isFlushingDrafts = true
        defer {
            isFlushingDrafts = false
            closeRetiredClientsIfIdle()
        }
        var announce = announce
        var saved = false
        var refused: Error?
        repeat {
            flushAgain = false
            announce = announce || announceAgain
            announceAgain = false
            for draft in pendingDrafts {
                // Its message is being sent: the send settles it (#38).
                if sendingDrafts[draft.id] != nil { continue }
                uploadingDraft = draft.id
                defer {
                    uploadingDraft = nil
                    let waiters = uploadWaiters
                    uploadWaiters = []
                    for waiter in waiters { waiter.resume() }
                }
                let serverId: String
                do {
                    let saved = try await service.saveDraftReportingLeftover(
                        draft.message, replacing: draft.replacing)
                    serverId = saved.id
                    if let leftover = saved.leftover { staleDrafts.insert(leftover) }
                } catch JMAPError.unauthorized {
                    // Not when it was the replaced credentials that failed.
                    if self.service === service { needsSignIn = true }
                    return
                } catch let error as MailError {
                    // Refused for good: it stays on the device, where it can be
                    // opened and copied. The others still go.
                    refused = error
                    continue
                } catch {
                    if announce || announceAgain { toast = Toast(message: Self.keptOnDevice, kind: .info) }
                    return
                }
                guard let index = pendingDrafts.firstIndex(where: { $0.id == draft.id }) else {
                    // Sent or emptied while this copy was on its way: not wanted.
                    try? await service.destroy([serverId])
                    continue
                }
                uploadedDrafts[draft.id] = serverId
                saved = true
                if pendingDrafts[index] == draft {
                    pendingDrafts.remove(at: index)
                } else {
                    // Edited again while saving: the newer copy replaces this one.
                    pendingDrafts[index].replacing = serverId
                }
                persistDrafts()
            }
        } while flushAgain
        if let refused {
            if announce { show(refused) }
        } else if announce, saved {
            toast = Toast(message: String(localized: "已存为草稿"), kind: .success)
        }
        if saved, let drafts = mailbox(role: .drafts)?.id, visible.contains(drafts) {
            await refreshList(drafts)
        }
    }

    /// Signing out: the old drafts are the server's business now.
    func forgetStaleDrafts() {
        staleDrafts = []
        UserDefaults.standard.removeObject(forKey: "notifiedUpTo-\(config.id)")
        UserDefaults.standard.removeObject(forKey: "notifiedIds-\(config.id)")
    }

    private func removeStaleDrafts() async {
        let stale = staleDrafts
        guard !stale.isEmpty, let service else { return }
        do {
            try await service.destroy(Array(stale))
            staleDrafts.subtract(stale)
        } catch {
            // Still out of reach: tried again on the next pass.
        }
    }

    /// A draft emptied and left: gone from the device and from Drafts,
    /// like Mail. Nothing in it to undo.
    func discardEmptiedDraft(_ draftId: String?, pending pendingId: UUID?) {
        let server = serverDraftId(draftId, pending: pendingId)
        discardPendingDraft(pendingId)
        if let pendingId { uploadedDrafts[pendingId] = nil }
        guard let server, !isClosed else { return }
        staleDrafts.insert(server)
        Task {
            await removeStaleDrafts()
            if let drafts = mailbox(role: .drafts)?.id, visible.contains(drafts) {
                await refreshList(drafts)
            }
        }
    }

    private static let keptOnDevice = String(localized: "没连上服务器，草稿先存在这台设备上，连上后会自动存进草稿箱")

    private func persistDrafts() {
        guard !isClosed else { return }
        do {
            let written = try outbox.save(pendingDrafts)
            // Drafts got back from a file it couldn't read at launch: kept
            // here too, or the next save would leave them out.
            if written.count > pendingDrafts.count {
                let ids = Set(pendingDrafts.map(\.id))
                pendingDrafts += written.filter { !ids.contains($0.id) }
            }
        } catch {
            Feedback.warning()
            toast = Toast(message: String(localized: "草稿没能存到这台设备上：\(error.localizedDescription)"))
        }
    }

    // MARK: Helpers

    /// Changes go straight to the server; offline (cached rows, no session)
    /// they would only show here and vanish on the next refresh.
    private func canChange() -> Bool {
        guard service == nil else { return true }
        show(NotConnected())
        return false
    }

    /// `revert`: puts the rows back as they were when the credentials were
    /// refused; the lists can't be reloaded to show the truth then.
    private func perform(
        failure: String?, revert: (() -> Void)? = nil, _ work: @escaping (MailService) async throws -> Void
    ) {
        guard let service else { return }
        Task {
            do {
                try await work(service)
                await refreshMailboxes()
            } catch JMAPError.unauthorized {
                revert?()
                needsSignIn = true
            } catch {
                // Put back what was changed ahead of the answer (the unread
                // counts, the thread cache), then read the lists again.
                revert?()
                if failure != nil { show(error) }
                for id in visible { await refreshList(id) }
            }
        }
    }

    /// The rows of a thread as they are now, by email id.
    private func rows(ofThread threadId: String) -> [String: Email] {
        var rows: [String: Email] = [:]
        for page in pages.values {
            for email in page.emails where email.threadId == threadId { rows[email.id] = email }
        }
        return rows
    }

    private func restore(_ rows: [String: Email], thread threadId: String) {
        updateRows(threadId: threadId) { if let before = rows[$0.id] { $0 = before } }
        threadCache[threadId] = nil
    }

    private func updateRows(threadId: String, _ change: (inout Email) -> Void) {
        for (mailboxId, var page) in pages {
            var changed = false
            for index in page.emails.indices where page.emails[index].threadId == threadId {
                change(&page.emails[index])
                changed = true
            }
            if changed { pages[mailboxId] = page }
        }
    }

    /// Takes a row out of a list and returns how to put it back.
    private func removeRow(_ email: Email, from mailboxId: String) -> @MainActor () -> Void {
        guard var page = pages[mailboxId], let index = page.emails.firstIndex(where: { $0.id == email.id }) else {
            return {}
        }
        let removed = page.emails.remove(at: index)
        page.total = page.total.map { max($0 - 1, 0) }
        pages[mailboxId] = page
        return { [weak self] in
            guard let self, var page = self.pages[mailboxId], !page.emails.contains(where: { $0.id == removed.id })
            else { return }
            page.emails.insert(removed, at: min(index, page.emails.count))
            page.total = page.total.map { $0 + 1 }
            self.pages[mailboxId] = page
        }
    }

    private func adjustUnread(_ mailboxId: String?, by delta: Int) {
        guard let mailboxId, let index = mailboxes.firstIndex(where: { $0.id == mailboxId }) else { return }
        mailboxes[index].unreadEmails = max(0, mailboxes[index].unreadEmails + delta)
        nodes = MailboxTree.nodes(mailboxes)
    }

    func show(_ error: Error) {
        guard !error.isCancellation else { return }
        if case JMAPError.unauthorized = error {
            needsSignIn = true
            return
        }
        Feedback.warning()
        toast = Toast(message: error.localizedDescription)
    }

    /// Background work fails quietly: the status line says so, no toast.
    /// Cancelled work (the screen that asked went away, a pull to refresh
    /// was interrupted) is not a connection problem and says nothing.
    private func handleBackground(_ error: Error) {
        guard !error.isCancellation else { return }
        if case JMAPError.unauthorized = error {
            needsSignIn = true
        } else {
            connectionError = error.localizedDescription
        }
    }

    private func persist() {
        guard !isClosed else { return }
        cache.save(
            MailSnapshot(
                mailboxes: mailboxes, pages: pages, savedAt: lastSync ?? Date(),
                hiddenAddresses: hiddenAddresses.sorted(), features: features,
                needsManagementGrant: needsManagementGrant))
    }
}
