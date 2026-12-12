import JMAP
import KeelCore
import SwiftUI

// MARK: - Store

/// The temporary addresses and the mail sent to them, shared by the list
/// and each address's page, so both show the same thing as it arrives.
@Observable @MainActor
final class TempMailStore {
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

    /// Codes found in the whole text of mails whose preview had none.
    private var bodyCodes: [String: String] = [:]
    private var bodyChecked: Set<String> = []
    /// Made here: kept when a list fetched before it came back without it.
    private var made: [MaskedEmail] = []
    /// Discarded here: a list fetched before that doesn't bring them back.
    private var discarded: Set<String> = []
    /// Bumped per mail fetch: an older fetch that returns late is dropped.
    private var mailGeneration = 0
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
        do {
            let all = try await service.maskedEmails()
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
        let isNews = !fetchedFor.isEmpty && merged.contains { !before.contains($0.id) && code(in: $0) != nil }
        withAnimation(Motion.standard) { mails = merged }
        fetchedFor = emails
        if isNews { Feedback.success() }
        await findCodesInBodies()
    }

    /// A code past the 256 characters of the preview: read the whole text
    /// of the newest few mails to each address that had none, once each.
    /// Per address, so a busy one doesn't keep another's code hidden.
    private func findCodesInBodies() async {
        var seen: Set<String> = []
        let unread = (addresses ?? []).flatMap { address in
            mails(for: address).prefix(3).filter {
                VerificationCode.find(in: $0) == nil && !bodyChecked.contains($0.id)
            }
        }
        .filter { seen.insert($0.id).inserted }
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
            if let code {
                withAnimation(Motion.standard) { bodyCodes[mail.id] = code }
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
                // clear them all, then try once more.
                _ = try await service.clearExpiredTemporaryAddresses()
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

    /// All the mail sent to these addresses, to the trash.
    private func trashMail(of addresses: [MaskedEmail]) async throws {
        let since = addresses.map { $0.createdAt ?? ($0.expiresAt ?? Date()).addingTimeInterval(-86_400) }.min()
        guard let since else { return }
        let theirs = try await account.emails(to: addresses.map(\.email), since: since, scanning: .max)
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

/// The "+" makes a random address and copies it; each row is one address
/// with its time left and the newest code sent to it.
struct TempMailView: View {
    let account: AccountModel
    /// Made by the tabs, which keep it going (see `AppTabsView`).
    let store: TempMailStore
    /// The address's page (and a message over it) pushed on the list.
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            ManagementGate(account: account, feature: "临时邮箱", systemImage: "timer") { _ in
                TempMailList(store: store)
            }
            .navigationTitle("临时邮箱")
        }
        .hidesTabBarWhenCompact(pushed: !path.isEmpty)
    }
}

private struct TempMailList: View {
    let store: TempMailStore
    @AppStorage(TempLifetime.storageKey) private var minutes = TempLifetime.standard.rawValue

    private var lifetime: TempLifetime { TempLifetime(rawValue: minutes) ?? .standard }

    var body: some View {
        let _ = store.tick
        let live = store.live
        let expired = store.expired
        List {
            if let error = store.error {
                Section {
                    StatusCard(color: .red, title: "出错了", detail: error)
                        .listRowBackground(Color.red.opacity(0.12))
                }
            }
            if !live.isEmpty {
                Section {
                    ForEach(live) { TempAddressRow(store: store, address: $0) }
                } footer: {
                    Text("轻点看收到的邮件，行尾的验证码点一下就拷贝。到期后发到那里的邮件会被退回。")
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
                .disabled(store.isMaking)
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
        .navigationDestination(for: TempAddressRoute.self) { route in
            TempAddressPage(store: store, id: route.id)
        }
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
        GeometryReader { proxy in
            ContentUnavailableView {
                Label("还没有临时邮箱", systemImage: "timer")
            } description: {
                Text("生成一个随机地址，拿去注册、收验证码，\(lifetime.title)后自动失效。")
            } actions: {
                Button("生成") {
                    Task { await store.make(lasting: lifetime) }
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .disabled(store.isMaking)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, proxy.size.height * 0.12)
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }
}

private struct TempAddressRoute: Hashable {
    let id: String
}

/// The address, its time left, and at the end the newest code (tap to
/// copy) or, before one comes, a copy button for the address.
private struct TempAddressRow: View {
    let store: TempMailStore
    let address: MaskedEmail

    var body: some View {
        let code = store.latestCode(for: address)
        let count = store.mails(for: address).count
        let isExpired = address.isExpired()
        NavigationLink(value: TempAddressRoute(id: address.id)) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(address.email)
                        .foregroundStyle(isExpired ? Color.secondary : Color.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    status(count: count, isExpired: isExpired)
                }
                Spacer(minLength: 0)
                // VoiceOver reads the row as one: the code is in its value,
                // copying in its actions.
                if let code, !isExpired {
                    CodeChip(store: store, code: code)
                        .accessibilityHidden(true)
                } else if !isExpired {
                    CopyIconButton(store: store, text: address.email, label: "拷贝地址")
                        .accessibilityHidden(true)
                }
            }
        }
        .accessibilityValue(code.map { "验证码 \($0)" } ?? "")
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
        .accessibilityAction(named: code.map { "拷贝验证码 \($0)" } ?? "拷贝验证码") {
            if let code { store.copy(code, isCode: true) }
        }
    }

    /// "还剩 14 分钟 · 等邮件中". Redrawn with the store's tick (every 15
    /// seconds), not every second: a list of ticking rows keeps VoiceOver
    /// and the system busy for nothing. The address's page counts seconds.
    private func status(count: Int, isExpired: Bool) -> some View {
        let _ = store.tick
        let mail = count == 0 ? (isExpired ? "没有收到邮件" : "等邮件中") : "\(count) 封邮件"
        return Group {
            if store.copied == address.email {
                Text("已拷贝").foregroundStyle(Color.accentColor)
            } else if let expiresAt = address.expiresAt, !isExpired {
                let left = expiresAt.timeIntervalSinceNow
                Text("\(left < 60 ? "不到 1 分钟" : MaskedText.remaining(until: expiresAt)) · \(mail)")
                    .foregroundStyle(left < 120 ? Color.orange : Color.secondary)
            } else {
                Text(mail).foregroundStyle(.secondary)
            }
        }
        .font(.footnote)
        .monospacedDigit()
        .lineLimit(1)
    }
}

/// The code at the end of a row: a small tinted capsule, tap to copy.
private struct CodeChip: View {
    let store: TempMailStore
    let code: String

    var body: some View {
        Button {
            store.copy(code, isCode: true)
        } label: {
            Text(store.copied == code ? "已拷贝" : code)
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .padding(.horizontal, 12)
                .frame(minHeight: 30)
                .background(Color.keelAccentSoft, in: Capsule())
                .foregroundStyle(Color.accentColor)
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
                .foregroundStyle(Color.accentColor)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
    }
}

// MARK: - One address

/// One address: the whole of it, its time left, and the mail sent to it.
private struct TempAddressPage: View {
    let store: TempMailStore
    let id: String
    @Environment(\.dismiss) private var dismiss
    @State private var reading: String?
    /// The email open in the reader, kept apart from the list: a refresh
    /// that drops it (moved to the trash) doesn't blank the open page.
    @State private var opened: Email?
    @State private var composing: ComposeRequest?

    private var account: AccountModel { store.account }

    var body: some View {
        if let address = store.address(id) {
            content(address)
        } else {
            // Discarded, here or elsewhere.
            ContentUnavailableView("这个地址已作废", systemImage: "timer")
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
                    CopyIconButton(store: store, text: address.email, label: "拷贝地址")
                }
                countdown(address)
            }
            Section("收到的邮件") {
                if mails.isEmpty {
                    HStack(spacing: 12) {
                        if !address.isExpired() { ProgressView() }
                        Text(address.isExpired() ? "没有收到邮件" : "等邮件中，发到这个地址的会出现在这里")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(mails, id: \.id) { mailRow($0) }
                }
            }
        }
        .navigationTitle(String(address.email.prefix { $0 != "." && $0 != "@" }))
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
        .navigationDestination(item: $reading) { _ in
            if let mail = opened {
                ThreadView(
                    account: account, email: mail,
                    mailboxId: mail.mailboxIds.first(where: \.value)?.key ?? account.inbox?.id ?? "",
                    compose: { composing = $0 },
                    close: { reading = nil })
            }
        }
        // Archive or delete in the reader closes it: undo from here, as
        // from the mail list.
        .safeAreaInset(edge: .bottom) {
            if let undo = account.undo {
                UndoBar(title: undo.title) { account.performUndo() }
            }
        }
        .animation(Motion.standard, value: account.undo?.id)
        .sheet(item: $composing) { request in
            ComposeView(account: account, request: request)
        }
    }

    private func countdown(_ address: MaskedEmail) -> some View {
        // Ticks while it runs; an expired one has nothing left to count.
        TimelineView(.periodic(from: .now, by: address.isExpired() ? 3600 : 1)) { context in
            let now = context.date
            if let expiresAt = address.expiresAt {
                let total = max(1, expiresAt.timeIntervalSince(address.createdAt ?? expiresAt.addingTimeInterval(-900)))
                let left = max(0, expiresAt.timeIntervalSince(now))
                let urgent = left < 60
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(left > 0 ? "还能用" : "已过期，发到这里的邮件会被退回")
                            .foregroundStyle(.secondary)
                        Spacer()
                        if left > 0 {
                            Text(MaskedText.countdown(until: expiresAt, now: now))
                                .monospacedDigit()
                                .foregroundStyle(urgent ? Color.orange : Color.primary)
                                .contentTransition(.numericText(countsDown: true))
                        }
                    }
                    ProgressView(value: min(left, total), total: total)
                        .tint(urgent ? .orange : .accentColor)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(left > 0 ? MaskedText.remaining(until: expiresAt, now: now) : "已过期")
            }
        }
    }

    private func mailRow(_ mail: Email) -> some View {
        let code = store.code(in: mail)
        return Button {
            opened = mail
            reading = mail.id
        } label: {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(mail.from?.first?.displayName ?? "未知发件人")
                            .font(.body.weight(mail.isSeen ? .regular : .semibold))
                            .lineLimit(1)
                        Spacer()
                        Text(MailDateFormatter.listString(for: mail.receivedAt))
                            .font(.subheadline)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Text(mail.subject?.isEmpty == false ? mail.subject! : "无主题")
                        .font(.subheadline)
                        .lineLimit(1)
                    if code == nil, let preview = mail.preview, !preview.isEmpty {
                        Text(preview)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                if let code {
                    CodeChip(store: store, code: code)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAction(named: code.map { "拷贝验证码 \($0)" } ?? "打开") {
            if let code { store.copy(code, isCode: true) }
        }
    }
}
