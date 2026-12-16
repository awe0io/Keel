import JMAP
import KeelCore
import SwiftUI

// MARK: - Store

/// A code that just came to a temporary address, shown at the top of the
/// screen wherever the app is.
struct ArrivedCode: Identifiable, Equatable {
    let id = UUID()
    let code: String
    let address: String
}

/// The temporary addresses and the mail sent to them, shared by the list
/// and each address's page, so both show the same thing as it arrives.
@Observable @MainActor
final class TempMailStore {
    /// The account keeps its store too (`tempMailStore()`) until it stops.
    let account: AccountModel
    /// Keel's temporary addresses, newest first; expired ones until cleared.
    private(set) var addresses: [MaskedEmail]?
    /// Mail sent to any of them, newest first.
    private(set) var mails: [Email] = []
    var error: String?
    private(set) var isMaking = false
    /// An address or code just copied, said so for a moment where it shows.
    private(set) var copied: String?
    /// Bumped every 30 seconds and when an address expires, for the rows'
    /// time left.
    private(set) var tick = 0
    /// The newest code to arrive since the app opened, until it is copied,
    /// dismissed or the addresses are opened.
    private(set) var arrived: ArrivedCode?
    /// The addresses are on screen: a code that comes is seen there, and
    /// is no news once they close.
    var isShowingAddresses = false
    /// When the newest mail announced (or seen in the open addresses) came:
    /// an older one found later, say in its whole text, doesn't replace it.
    private var announcedUpTo = Date.distantPast
    /// Mail new since an earlier look whose whole text is still to be read
    /// for a code: still news when a failed read is tried again.
    private var pendingNews: Set<String> = []

    /// Codes found in the whole text of mails whose preview had none.
    private var bodyCodes: [String: String] = [:]
    private var bodyChecked: Set<String> = []
    /// Being read now: not read twice by overlapping looks (#73).
    private var bodyChecking: Set<String> = []
    /// When a window last polled: others on screen skip a turn.
    private var lastPoll = Date.distantPast

    /// Whether this window should poll now: none did in the last 10 seconds.
    func claimPoll() -> Bool {
        guard Date().timeIntervalSince(lastPoll) >= 10 else { return false }
        lastPoll = Date()
        return true
    }
    /// Made here: kept when a list fetched before it came back without it.
    private var made: [MaskedEmail] = []
    /// Discarded here: a list fetched before that doesn't bring them back.
    private var discarded: Set<String> = []
    /// Bumped per mail fetch: an older fetch that returns late is dropped.
    private var mailGeneration = 0
    /// Bumped per address fetch: an older one that returns late would drop
    /// an address made in between.
    private var loadGeneration = 0
    /// Mail that came after the app opened is news even on the first look:
    /// a code can arrive before the first fetch of a just-made address.
    private let openedAt = Date()
    /// A full fetch was asked for and hasn't landed: the next fetch, even a
    /// poll that overtook it, is a full one.
    private var needsFull = true
    /// The addresses the mail in hand was matched against: a new one needs
    /// a full fetch.
    private var fetchedFor: Set<String> = []

    init(account: AccountModel) {
        self.account = account
    }

    /// Nil once the credentials were rejected: nothing more is asked.
    private var service: MailService? {
        account.features.management && !account.needsSignIn ? account.service : nil
    }

    var live: [MaskedEmail] {
        let now = Date()
        return (addresses ?? []).filter { !$0.isExpired(at: now) }
    }

    var expired: [MaskedEmail] {
        let now = Date()
        return (addresses ?? []).filter { $0.isExpired(at: now) }
    }

    func address(_ id: String) -> MaskedEmail? {
        addresses?.first { $0.id == id }
    }

    func mails(for address: MaskedEmail) -> [Email] {
        mails.filter { TempMail.isAddressed($0, to: address.email) }
    }

    func code(in email: Email) -> String? {
        VerificationCode.find(in: email) ?? bodyCodes[email.id]
    }

    /// The newest code sent to an address.
    func latestCode(for address: MaskedEmail) -> String? {
        for email in mails(for: address) {
            if let code = code(in: email) { return code }
        }
        return nil
    }

    func bumpTick() { tick += 1 }

    // MARK: Loading

    func load() async {
        guard let service else { return }
        loadGeneration += 1
        let generation = loadGeneration
        do {
            let all = try await service.maskedEmails()
            guard generation == loadGeneration else { return }
            account.noteHiddenAddresses(all)
            // Expired over an hour ago: nothing will arrive, and each one
            // counts against the server's limit. Only Keel's own.
            // Their mail goes to the trash first: once an address is gone
            // nothing finds its mail again, so it waits for the next look
            // when that fails.
            let cutoff = Date().addingTimeInterval(-3600)
            let due = all.filter { TempMail.isOurs($0) && ($0.expiresAt ?? cutoff) < cutoff }
            var tidied: [MaskedEmail] = []
            if !due.isEmpty, (try? await trashMail(of: due)) != nil { tidied = due }
            let stale = (try? await service.clearExpiredTemporaryAddresses(among: tidied, before: cutoff)) ?? []
            // A newer look began while tidying: its list is the one to show,
            // and this older one would drop an address made in between.
            guard generation == loadGeneration else { return }
            // Switched off elsewhere: it takes no mail, so it is not offered.
            let fetched = all.filter {
                TempMail.isOurs($0) && $0.enable && !stale.contains($0.id) && !discarded.contains($0.id)
            }
            // Made here after this list was read: keep it. Anything the
            // server listed (cleared, switched off, or fine) it speaks for.
            made.removeAll { mine in all.contains { $0.id == mine.id } }
            let missing = made.filter { mine in addresses?.contains { $0.id == mine.id } != false }
            withAnimation(Motion.standard) {
                addresses = (fetched + missing)
                    .sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
            }
            error = nil
        } catch {
            account.noteFailure(error)
            self.error = MaskedText.message(for: error)
        }
    }

    /// `full`: everything since the oldest address was made. Otherwise only
    /// what came after the newest mail already here, added to it.
    func loadMail(full: Bool) async {
        if full { needsFull = true }
        guard let addresses, !addresses.isEmpty else {
            mails = []
            return
        }
        let emails = Set(addresses.map { $0.email.lowercased() })
        let full = needsFull || !emails.isSubset(of: fetchedFor)
        let start = addresses.map { $0.createdAt ?? ($0.expiresAt ?? Date()).addingTimeInterval(-86_400) }.min()!
        let since = full ? start : max(start, (mails.first?.receivedAt ?? start).addingTimeInterval(-1))
        mailGeneration += 1
        let generation = mailGeneration
        guard let found = try? await account.emails(to: Array(emails), since: since),
            generation == mailGeneration
        else { return }
        if full { needsFull = false }
        let before = Set(mails.map(\.id))
        let merged: [Email]
        if full {
            merged = found
        } else {
            let known = Set(found.map(\.id))
            merged = (found + mails.filter { !known.contains($0.id) }).sorted { $0.receivedAt > $1.receivedAt }
        }
        // New since the last look, not the first look's backlog: on the
        // first look only what came after the app opened.
        let fresh = Set(
            merged.filter { !before.contains($0.id) && (!fetchedFor.isEmpty || $0.receivedAt > openedAt) }
                .map(\.id))
        withAnimation(Motion.standard) { mails = merged }
        fetchedFor = emails
        if let news = merged.first(where: { fresh.contains($0.id) && code(in: $0) != nil }) {
            announce(news)
        }
        pendingNews = pendingNews.union(fresh).intersection(merged.map(\.id))
        await findCodesInBodies()
    }

    /// Says a code came: a tap, the banner, and VoiceOver.
    private func announce(_ mail: Email) {
        // A code goes stale in minutes: an old one turning up (an address
        // first seen here, made on another device) is not news.
        guard mail.receivedAt > Date().addingTimeInterval(-600), mail.receivedAt > announcedUpTo,
            let code = code(in: mail)
        else { return }
        announcedUpTo = mail.receivedAt
        Feedback.success()
        // Open, the list shows it already.
        if isShowingAddresses {
            arrived = nil
            return
        }
        let address = (addresses ?? []).first { TempMail.isAddressed(mail, to: $0.email) }?.email ?? ""
        arrived = ArrivedCode(code: code, address: address)
        AccessibilityNotification.Announcement(String(localized: "收到验证码 \(code)")).post()
    }

    func dismissArrived(_ which: ArrivedCode? = nil) {
        if which == nil || arrived?.id == which?.id { arrived = nil }
    }

    /// A code past the 256 characters of the preview: read the whole text
    /// of the newest few mails to each address that had none, once each.
    /// Per address, so a busy one doesn't keep another's code hidden.
    private func findCodesInBodies() async {
        var seen: Set<String> = []
        let unread = (addresses ?? []).flatMap { address in
            mails(for: address).prefix(3).filter {
                VerificationCode.find(in: $0) == nil && !bodyChecked.contains($0.id) && !bodyChecking.contains($0.id)
            }
        }
        .filter { seen.insert($0.id).inserted }
        bodyChecking.formUnion(unread.map(\.id))
        defer { bodyChecking.subtract(unread.map(\.id)) }
        for mail in unread {
            let code: String?
            do {
                code = try await account.verificationCode(inBodyOf: mail)
            } catch {
                // Signed out: stop. Otherwise (offline, say) try again on
                // the next fetch.
                if account.needsSignIn { return }
                continue
            }
            bodyChecked.insert(mail.id)
            let isNews = pendingNews.remove(mail.id) != nil
            if let code {
                withAnimation(Motion.standard) { bodyCodes[mail.id] = code }
                if isNews { announce(mail) }
            }
        }
    }

    // MARK: Actions

    /// Makes an address and copies it, ready to paste.
    func make(lasting lifetime: TempLifetime) async {
        guard !isMaking, let service else { return }
        isMaking = true
        defer { isMaking = false }
        func create() async throws -> MaskedEmail {
            try await service.createMaskedEmail(
                description: TempMail.marker, expiresAt: lifetime.expiry(), prefix: TempMail.randomPrefix())
        }
        do {
            let new: MaskedEmail
            do {
                new = try await create()
            } catch MailError.rejected(let rejection) where rejection.type == "overQuota" {
                // Expired ones still count, even those not an hour old yet:
                // clear them all, then try once more. Their mail goes to the
                // trash first, as in `load`: once an address is gone nothing
                // finds its mail in the hidden folder again.
                let now = Date()
                let expired = try await service.maskedEmails().filter { TempMail.isOurs($0) && $0.isExpired(at: now) }
                try await trashMail(of: expired)
                // The same list as the mail just cleared: one that expired
                // in between keeps its mail until the next look.
                _ = try await service.clearExpiredTemporaryAddresses(among: expired, before: now)
                await load()
                new = try await create()
            }
            made.append(new)
            account.noteHiddenAddresses([new])
            withAnimation(Motion.standard) {
                addresses = [new] + (addresses ?? []).filter { $0.id != new.id }
            }
            error = nil
            copy(new.email)
        } catch {
            account.noteFailure(error)
            Feedback.warning()
            self.error = MaskedText.message(for: error)
        }
    }

    func discard(_ address: MaskedEmail) {
        guard let service else { return }
        discarded.insert(address.id)
        withAnimation(Motion.standard) {
            addresses?.removeAll { $0.id == address.id }
        }
        Task {
            var switchedOff = false
            do {
                // Switched off first, so nothing more arrives; then its mail
                // goes to the trash, all of it, not only what this list has
                // fetched: once it is gone nothing finds that mail again.
                if address.enable {
                    try await service.setMaskedEmail(address.id, enabled: false)
                    switchedOff = true
                }
                try await trashMail(of: [address])
                try await service.destroyMaskedEmail(address.id)
                await loadMail(full: true)
            } catch {
                // Still there: show it again, as it was, and why.
                if switchedOff { try? await service.setMaskedEmail(address.id, enabled: true) }
                account.noteFailure(error)
                discarded.remove(address.id)
                await load()
                self.error = MaskedText.message(for: error)
            }
        }
    }

    /// All the mail sent to these addresses, to the trash. Not a mail
    /// also sent to an address still in use: it stays there (#73).
    private func trashMail(of addresses: [MaskedEmail]) async throws {
        let since = addresses.map { $0.createdAt ?? ($0.expiresAt ?? Date()).addingTimeInterval(-86_400) }.min()
        guard let since else { return }
        let going = Set(addresses.map(\.id))
        let staying = (self.addresses ?? []).filter { !going.contains($0.id) && !$0.isExpired() }.map(\.email)
        let theirs = try await account.emails(to: addresses.map(\.email), since: since, scanning: .max)
            .filter { email in !staying.contains { TempMail.isAddressed(email, to: $0) } }
        try await account.trashMail(theirs)
    }

    func copy(_ text: String, isCode: Bool = false) {
        // A code is no use after a few minutes; an address outlives that.
        Clipboard.copy(text, expiresIn: isCode ? 300 : nil)
        Feedback.success()
        copied = text
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if copied == text { copied = nil }
        }
    }
}

// MARK: - List

/// The "+" makes a random address and copies it. Each address is a group:
/// its time left, then the newest mail sent to it with the code at the end,
/// one tap to read and one to copy. Shown in a sheet from the mailboxes.
struct TempMailView: View {
    let account: AccountModel
    /// Kept going by `AccountRootView`, sheet open or not.
    let store: TempMailStore
    /// An address's page, and a message over the list or the page.
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            ManagementGate(account: account, feature: String(localized: "临时邮箱"), systemImage: "timer") { _ in
                TempMailList(store: store, path: $path)
            }
            .navigationTitle("临时邮箱")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

// MARK: - In the mailboxes

/// "临时邮箱" in the mailboxes. Says how the newest address is doing: its
/// time left, or the code sent to it, copied with a tap without opening
/// anything. A tap on the row opens the addresses; a long press makes one
/// and copies it, still without opening anything.
struct TempMailEntryRow: View {
    let account: AccountModel
    let store: TempMailStore
    let open: () -> Void
    @AppStorage(TempLifetime.storageKey) private var minutes = TempLifetime.standard.rawValue

    private var lifetime: TempLifetime { TempLifetime(rawValue: minutes) ?? .standard }

    var body: some View {
        let _ = store.tick
        let newest = store.live.first
        let code = newest.flatMap { store.latestCode(for: $0) }
        Button(action: open) {
            HStack(spacing: 12) {
                Label("临时邮箱", systemImage: "timer")
                    .foregroundStyle(Color.primary)
                Spacer(minLength: 0)
                trailing(newest: newest, code: code)
            }
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("temp-mail-entry")
        .accessibilityValue(summary(newest: newest, code: code))
        .contextMenu {
            if account.features.management {
                Button {
                    make()
                } label: {
                    Label("生成临时邮箱 · \(lifetime.title)", systemImage: "plus")
                }
                .disabled(store.isMaking)
            }
            if let newest {
                Button {
                    store.copy(newest.email)
                } label: {
                    Label("拷贝 \(newest.email)", systemImage: "doc.on.doc")
                }
            }
            if let code {
                Button {
                    store.copy(code, isCode: true)
                } label: {
                    Label("拷贝验证码 \(code)", systemImage: "number")
                }
            }
        }
        .accessibilityAction(named: "生成临时邮箱并拷贝") { make() }
        // Only with a code: without one the action did nothing.
        .accessibilityActions {
            if let code {
                Button("拷贝验证码 \(code)") { store.copy(code, isCode: true) }
            }
        }
    }

    @ViewBuilder
    private func trailing(newest: MaskedEmail?, code: String?) -> some View {
        if store.isMaking {
            ProgressView()
        } else if let newest, store.copied == newest.email {
            Text("地址已拷贝")
                .font(.subheadline)
                .foregroundStyle(Color.green)
        } else if let code {
            CodeChip(store: store, code: code)
                .accessibilityHidden(true)
        } else if let expiresAt = newest?.expiresAt {
            let left = expiresAt.timeIntervalSinceNow
            Text(left < 60 ? String(localized: "不到 1 分钟") : MaskedText.remaining(until: expiresAt))
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(left < 120 ? Color.red : Color.secondary)
        }
    }

    private func summary(newest: MaskedEmail?, code: String?) -> String {
        guard let newest, let expiresAt = newest.expiresAt else { return "" }
        let left = MaskedText.remaining(until: expiresAt)
        return code.map { String(localized: "\(left)，验证码 \($0)") } ?? left
    }

    private func make() {
        guard account.features.management else { return open() }
        Task {
            await store.make(lasting: lifetime)
            // Nothing on screen shows the store's error: say it here.
            if let error = store.error { account.toast = Toast(message: error) }
        }
    }
}

/// A code just sent to a temporary address, at the top of the screen:
/// a tap copies it, a swipe up puts it away.
struct CodeBanner: View {
    let store: TempMailStore
    let arrived: ArrivedCode

    var body: some View {
        let copied = store.copied == arrived.code
        HStack(spacing: 12) {
            Image(systemName: copied ? "checkmark.circle.fill" : "timer")
                // Copied is done, so green (hard rule 21).
                .foregroundStyle(copied ? Color.green : Color.accentColor)
                .contentTransition(.symbolEffect(.replace))
            VStack(alignment: .leading, spacing: 2) {
                Text("验证码 \(arrived.code)")
                    .font(.body.weight(.semibold))
                    .monospacedDigit()
                Text(copied ? String(localized: "已拷贝") : String(localized: "\(name) · 轻点拷贝"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .floatingGlass(in: Capsule())
        .padding(.horizontal, 16)
        .contentShape(Capsule())
        .onTapGesture(perform: copyAndDismiss)
        .gesture(
            DragGesture(minimumDistance: 12).onEnded { drag in
                if drag.translation.height < 0 {
                    withAnimation(Motion.standard) { store.dismissArrived(arrived) }
                }
            }
        )
        // Long enough to switch apps and come back for it.
        .task(id: arrived.id) {
            try? await Task.sleep(for: .seconds(30))
            withAnimation(Motion.standard) { store.dismissArrived(arrived) }
        }
        .slideTransition(from: .top)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("验证码 \(arrived.code)，发到 \(name)")
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("轻点拷贝")
        .accessibilityAction { copyAndDismiss() }
    }

    private func copyAndDismiss() {
        store.copy(arrived.code, isCode: true)
        Task {
            try? await Task.sleep(for: .seconds(1.2))
            withAnimation(Motion.standard) { store.dismissArrived(arrived) }
        }
    }

    /// The address's name, before the dot the server adds.
    private var name: String {
        String(arrived.address.prefix { $0 != "." && $0 != "@" })
    }
}

/// A page pushed on the temporary addresses: one address, or a message
/// sent to one. The message itself, not its id, so a refresh that drops it
/// (moved to the trash) doesn't blank the open page.
private enum TempRoute: Hashable {
    case address(String)
    case mail(Email)
}

private struct TempMailList: View {
    let store: TempMailStore
    @Binding var path: NavigationPath
    @AppStorage(TempLifetime.storageKey) private var minutes = TempLifetime.standard.rawValue
    @State private var composing: ComposeRequest?
    /// The main list's undo, there when this sheet opened: not offered here.
    @State private var undoFromElsewhere: UUID?

    init(store: TempMailStore, path: Binding<NavigationPath>) {
        self.store = store
        _path = path
        _undoFromElsewhere = State(initialValue: store.account.undo?.id)
    }

    private var lifetime: TempLifetime { TempLifetime(rawValue: minutes) ?? .standard }
    private var account: AccountModel { store.account }

    var body: some View {
        let _ = store.tick
        let live = store.live
        let expired = store.expired
        List {
            if let error = store.error {
                Section {
                    // A plain row with red words, not a red card (hard rule 15).
                    StatusCard(color: .red, title: String(localized: "出错了"), detail: error)
                }
            }
            ForEach(live) { address in
                Section {
                    TempAddressRow(store: store, address: address)
                    // The newest few; the address's page has them all.
                    ForEach(store.mails(for: address).prefix(3), id: \.id) { mail in
                        TempMailRow(store: store, mail: mail)
                    }
                } footer: {
                    if address.id == live.last?.id {
                        Text("到期后发到这些地址的邮件会被退回。")
                    }
                }
            }
            if !expired.isEmpty {
                Section {
                    ForEach(expired) { TempAddressRow(store: store, address: $0) }
                } header: {
                    Text("已过期")
                } footer: {
                    Text("一小时后自动清掉。")
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Menu {
                    Picker("有效期", selection: $minutes) {
                        ForEach(TempLifetime.allCases) { option in
                            Text(option.title).tag(option.rawValue)
                        }
                    }
                } label: {
                    // Words, not just an icon: what a new address will last.
                    Text("\(Image(systemName: "timer")) \(lifetime.title)")
                }
                .accessibilityLabel("新地址的有效期，\(lifetime.title)")
                .accessibilityIdentifier("temp-mail-lifetime")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await store.make(lasting: lifetime) }
                } label: {
                    if store.isMaking {
                        ProgressView()
                    } else {
                        Label("生成临时邮箱", systemImage: "plus")
                    }
                }
                // Not before the list is read: the server's limit counts them.
                .disabled(store.isMaking || store.addresses == nil)
                .accessibilityIdentifier("make-temp-mail")
            }
        }
        .overlay {
            if store.addresses == nil && store.error == nil {
                ProgressView()
            } else if store.addresses?.isEmpty == true {
                empty
            }
        }
        // For the whole stack: the address's page opens its mail through
        // these too.
        .navigationDestination(for: TempRoute.self) { route in
            switch route {
            case .address(let id):
                TempAddressPage(store: store, id: id)
            case .mail(let mail):
                ThreadView(
                    account: account, email: mail,
                    mailboxId: account.home(of: mail) ?? account.inbox?.id ?? "",
                    compose: { composing = $0 },
                    close: { if !path.isEmpty { path.removeLast() } })
            }
        }
        .sheet(item: $composing) { request in
            ComposeView(account: account, request: request)
        }
        // Archive or delete in the reader closes it: undo from here, as
        // from the mail list.
        .safeAreaInset(edge: .bottom) {
            if let undo = account.undo, undo.id != undoFromElsewhere {
                UndoBar(title: undo.title) { account.performUndo() }
            }
        }
        .animation(Motion.standard, value: account.undo?.id)
        .refreshable {
            await store.load()
            await store.loadMail(full: true)
        }
        .task(id: live.compactMap(\.expiresAt).min()) {
            // Move the next one to expire the moment it does.
            guard let next = live.compactMap(\.expiresAt).min() else { return }
            try? await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow) + 0.5))
            if !Task.isCancelled { store.bumpTick() }
        }
    }

    private var empty: some View {
        ContentUnavailableView {
            Label("还没有临时邮箱", systemImage: "timer")
        } description: {
            Text("生成一个随机地址，拿去注册、收验证码，\(lifetime.title)后自动失效。")
        } actions: {
            Button("生成") {
                Task { await store.make(lasting: lifetime) }
            }
            // Blue with white, not grey with blue: that hardly showed
            // on the dark sheet (the user's screenshot).
            .prominentGlassButton()
            .disabled(store.isMaking)
        }
        .inUpperThird()
    }
}

/// The address, its time left, and a copy button at the end. Its mail is
/// listed under it, each code at the end of its own row.
private struct TempAddressRow: View {
    let store: TempMailStore
    let address: MaskedEmail

    var body: some View {
        let code = store.latestCode(for: address)
        let isExpired = address.isExpired()
        NavigationLink(value: TempRoute.address(address.id)) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(address.email)
                        .foregroundStyle(isExpired ? Color.secondary : Color.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    TempStatusLine(store: store, address: address)
                        .font(.footnote)
                }
                Spacer(minLength: 0)
                // VoiceOver reads the row as one: the code is in its value,
                // copying in its actions.
                if !isExpired {
                    CopyIconButton(store: store, text: address.email, label: String(localized: "拷贝地址"))
                        .accessibilityHidden(true)
                }
            }
        }
        .accessibilityValue(code.map { String(localized: "验证码 \($0)") } ?? "")
        .accessibilityIdentifier("temp-mail-row")
        .swipeActions {
            Button("作废", role: .destructive) { store.discard(address) }
        }
        .contextMenu {
            Button {
                store.copy(address.email)
            } label: {
                Label("拷贝地址", systemImage: "doc.on.doc")
            }
            if let code {
                Button {
                    store.copy(code, isCode: true)
                } label: {
                    Label("拷贝验证码 \(code)", systemImage: "number")
                }
            }
            Button(role: .destructive) {
                store.discard(address)
            } label: {
                Label("作废", systemImage: "trash")
            }
        }
        .accessibilityAction(named: "拷贝地址") { store.copy(address.email) }
        // Only with a code: without one the action did nothing.
        .accessibilityActions {
            if let code {
                Button("拷贝验证码 \(code)") { store.copy(code, isCode: true) }
            }
        }
    }
}

/// "还剩 14 分钟 · 等邮件中", or "已拷贝" for a moment. Redrawn with the
/// store's tick (every 15 seconds), not every second: a list of ticking
/// rows keeps VoiceOver and the system busy for nothing. The address's
/// page counts seconds.
private struct TempStatusLine: View {
    let store: TempMailStore
    let address: MaskedEmail

    var body: some View {
        let _ = store.tick
        let count = store.mails(for: address).count
        let isExpired = address.isExpired()
        let mail = count == 0 ? (isExpired ? String(localized: "没有收到邮件") : String(localized: "等邮件中")) : String(localized: "\(count) 封邮件")
        Group {
            if store.copied == address.email {
                Text("已拷贝").foregroundStyle(Color.green)
            } else if let expiresAt = address.expiresAt, !isExpired {
                let left = expiresAt.timeIntervalSinceNow
                Text("\(left < 60 ? String(localized: "不到 1 分钟") : MaskedText.remaining(until: expiresAt)) · \(mail)")
                    .foregroundStyle(left < 120 ? Color.red : Color.secondary)
            } else {
                Text(mail).foregroundStyle(.secondary)
            }
        }
        .monospacedDigit()
        .lineLimit(1)
    }
}

/// A message sent to an address: who, what, and its code at the end.
/// Tap to read; the code copies on its own.
private struct TempMailRow: View {
    let store: TempMailStore
    let mail: Email

    var body: some View {
        let code = store.code(in: mail)
        NavigationLink(value: TempRoute.mail(mail)) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(mail.from?.first?.displayName ?? String(localized: "未知发件人"))
                            .font(.subheadline.weight(mail.isSeen ? .regular : .semibold))
                            .lineLimit(1)
                        Spacer()
                        Text(MailDateFormatter.listString(for: mail.receivedAt))
                            .font(.footnote)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Text(mail.subject?.isEmpty == false ? mail.subject! : String(localized: "无主题"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let code {
                    CodeChip(store: store, code: code)
                }
            }
        }
        // Only with a code: without one the action did nothing.
        .accessibilityActions {
            if let code {
                Button("拷贝验证码 \(code)") { store.copy(code, isCode: true) }
            }
        }
    }
}

/// The code at the end of a row: a small tinted capsule, tap to copy.
struct CodeChip: View {
    let store: TempMailStore
    let code: String

    var body: some View {
        Button {
            store.copy(code, isCode: true)
        } label: {
            Text(store.copied == code ? String(localized: "已拷贝") : code)
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .padding(.horizontal, 12)
                .frame(minHeight: 30)
                .background(Color.keelAccentSoft, in: Capsule())
                // Copied is done: green, as everywhere (hard rule 21).
                .foregroundStyle(store.copied == code ? Color.green : Color.accentColor)
                // The capsule stays small; the tap area is 44 high.
                .padding(.vertical, 7)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("拷贝验证码 \(code)")
    }
}

/// A small copy icon at the end of a row, 44 points to tap.
private struct CopyIconButton: View {
    let store: TempMailStore
    let text: String
    let label: String

    var body: some View {
        Button {
            store.copy(text)
        } label: {
            Image(systemName: store.copied == text ? "checkmark" : "doc.on.doc")
                .font(.body)
                .foregroundStyle(store.copied == text ? Color.green : Color.accentColor)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
    }
}

// MARK: - One address

/// One address: the whole of it, its time left, and all the mail sent to
/// it. A message opens through the list's destinations.
private struct TempAddressPage: View {
    let store: TempMailStore
    let id: String
    @Environment(\.dismiss) private var dismiss
    /// An undo there before this page opened belongs to another page.
    @State private var undoFromElsewhere: UUID?

    init(store: TempMailStore, id: String) {
        self.store = store
        self.id = id
        _undoFromElsewhere = State(initialValue: store.account.undo?.id)
    }

    private var account: AccountModel { store.account }

    var body: some View {
        if let address = store.address(id) {
            content(address)
        } else {
            // Discarded, here or elsewhere.
            EmptyState(title: String(localized: "这个地址已作废"), systemImage: "timer")
        }
    }

    private func content(_ address: MaskedEmail) -> some View {
        let mails = store.mails(for: address)
        return List {
            Section {
                HStack(spacing: 12) {
                    Text(address.email)
                        .foregroundStyle(address.isExpired() ? Color.secondary : Color.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("temp-mail-address")
                    Spacer(minLength: 0)
                    CopyIconButton(store: store, text: address.email, label: String(localized: "拷贝地址"))
                }
                countdown(address)
            }
            Section("收到的邮件") {
                if mails.isEmpty {
                    HStack(spacing: 12) {
                        if !address.isExpired() { ProgressView() }
                        Text(address.isExpired() ? String(localized: "没有收到邮件") : String(localized: "等邮件中，发到这个地址的会出现在这里"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(mails, id: \.id) { TempMailRow(store: store, mail: $0) }
                }
            }
        }
        .navigationTitle(TempMail.shortName(of: address))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        store.copy(address.email)
                    } label: {
                        Label("拷贝地址", systemImage: "doc.on.doc")
                    }
                    Button(role: .destructive) {
                        store.discard(address)
                        dismiss()
                    } label: {
                        Label("作废这个地址", systemImage: "trash")
                    }
                } label: {
                    Label("更多", systemImage: "ellipsis")
                }
            }
        }
        .refreshable { await store.loadMail(full: true) }
        // Archive or delete in the reader comes back here: undo from here.
        .safeAreaInset(edge: .bottom) {
            if let undo = account.undo, undo.id != undoFromElsewhere {
                UndoBar(title: undo.title) { account.performUndo() }
            }
        }
        .animation(Motion.standard, value: account.undo?.id)
    }

    private func countdown(_ address: MaskedEmail) -> some View {
        // Ticks while it runs; an expired one has nothing left to count.
        TimelineView(.periodic(from: .now, by: address.isExpired() ? 3600 : 1)) { context in
            let now = context.date
            if let expiresAt = address.expiresAt {
                let total = max(1, expiresAt.timeIntervalSince(address.createdAt ?? expiresAt.addingTimeInterval(-900)))
                let left = max(0, expiresAt.timeIntervalSince(now))
                let urgent = left < 120
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(left > 0 ? String(localized: "还能用") : String(localized: "已过期，发到这里的邮件会被退回"))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if left > 0 {
                            Text(MaskedText.countdown(until: expiresAt, now: now))
                                .monospacedDigit()
                                .foregroundStyle(urgent ? Color.red : Color.primary)
                                .contentTransition(.numericText(countsDown: true))
                        }
                    }
                    ProgressView(value: min(left, total), total: total)
                        .tint(urgent ? .red : .accentColor)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(left > 0 ? MaskedText.remaining(until: expiresAt, now: now) : String(localized: "已过期"))
            }
        }
    }
}

extension TempMail {
    /// "calm_otter27": the random name before the server's string.
    static func shortName(of address: MaskedEmail) -> String {
        String(address.email.prefix { $0 != "." && $0 != "@" })
    }
}
