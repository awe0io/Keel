import JMAP
import KeelCore
import SwiftUI

/// How long a new temporary address lasts: 15 minutes unless changed,
/// enough for a sign-up code.
enum TempLifetime: Int, CaseIterable, Identifiable {
    case five = 5, ten = 10, fifteen = 15, half = 30, hour = 60, day = 1440

    static let storageKey = "tempMailMinutes"
    static let standard = TempLifetime.fifteen

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .hour: "1 小时"
        case .day: "1 天"
        default: "\(rawValue) 分钟"
        }
    }

    func expiry(from now: Date = Date()) -> Date {
        now.addingTimeInterval(TimeInterval(rawValue * 60))
    }
}

enum MaskedText {
    /// "14:32" under an hour, "5:14:32" under a day, else "还剩 3 天".
    static func countdown(until date: Date, now: Date = Date()) -> String {
        let seconds = Int(date.timeIntervalSince(now).rounded(.up))
        if seconds <= 0 { return "已过期" }
        if seconds >= 86_400 { return "还剩 \(seconds / 86_400) 天" }
        let h = seconds / 3600, m = seconds % 3600 / 60, s = seconds % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%d:%02d", m, s)
    }

    /// "还剩 5 分钟", for a row that doesn't tick.
    static func remaining(until date: Date, now: Date = Date()) -> String {
        let seconds = date.timeIntervalSince(now)
        if seconds <= 0 { return "已过期" }
        if seconds < 3600 { return "还剩 \(max(1, Int(seconds / 60))) 分钟" }
        if seconds < 86_400 { return "还剩 \(Int(seconds / 3600)) 小时" }
        return "还剩 \(Int(seconds / 86_400)) 天"
    }

    static func message(for error: Error) -> String {
        if case MailError.rejected(let rejection) = error, rejection.type == "overQuota" {
            return "地址数量到服务器的上限了，删掉不用的再建。"
        }
        return error.localizedDescription
    }
}

/// What a page built on Stalwart's management API shows before it can:
/// connecting, a token that needs a second grant, or a server without it.
struct ManagementGate<Content: View>: View {
    let account: AccountModel
    let feature: String
    let systemImage: String
    @ViewBuilder let content: (MailService) -> Content
    @State private var granting = false

    var body: some View {
        if account.needsSignIn {
            EmptyState(title: "登录已失效", systemImage: "person.crop.circle.badge.exclamationmark",
                detail: "在“邮件”里重新登录后再用。")
        } else if account.features.management, let service = account.service {
            content(service)
        } else if account.needsManagementGrant {
            GeometryReader { proxy in
                ContentUnavailableView {
                    Label("要再授权一次", systemImage: systemImage)
                } description: {
                    Text("登录时 Keel 只请求了收发邮件的权限，\(feature)要完整的账号权限。")
                } actions: {
                    Button("再授权") { granting = true }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, proxy.size.height * 0.12)
                .frame(maxHeight: .infinity, alignment: .top)
            }
            .sheet(isPresented: $granting) {
                SignInView(existing: account.config, grantingManagement: true)
            }
        } else if account.service == nil || !account.managementChecked {
            if let error = account.connectionError {
                EmptyState(title: "连不上服务器", systemImage: "wifi.exclamationmark", detail: error)
            } else {
                ProgressView()
            }
        } else {
            EmptyState(title: "服务器没开放\(feature)", systemImage: systemImage, detail: "要 Stalwart 1.2 以上的服务器。")
        }
    }
}

// MARK: - Temporary addresses

/// One tap makes a random address that stops working after a while; the
/// mail sent to it, and the code in that mail, show up right below.
struct TempMailView: View {
    let account: AccountModel

    var body: some View {
        NavigationStack {
            ManagementGate(account: account, feature: "临时邮箱", systemImage: "timer") { service in
                TempMailPage(account: account, service: service)
            }
            .navigationTitle("临时邮箱")
        }
    }
}

private struct TempMailPage: View {
    let account: AccountModel
    let service: MailService
    @AppStorage(TempLifetime.storageKey) private var minutes = TempLifetime.standard.rawValue
    /// Temporary addresses, newest first; expired ones only until cleared.
    @State private var addresses: [MaskedEmail]?
    @State private var currentId: String?
    @State private var mails: [Email] = []
    @State private var error: String?
    @State private var isMaking = false
    @State private var copied: String?
    @State private var reading: String?
    /// The email open in the reader, kept apart from `mails`: a refresh
    /// that drops it (moved to the trash) doesn't blank the open page.
    @State private var opened: Email?
    @State private var composing: ComposeRequest?
    /// Codes found in the whole text of mails whose preview had none.
    @State private var bodyCodes: [String: String] = [:]
    @State private var bodyChecked: Set<String> = []
    /// Bumped per mail fetch: an older fetch that returns late is dropped.
    @State private var mailGeneration = 0
    /// A full fetch was asked for and hasn't landed: the next fetch, even
    /// a poll that overtook it, is a full one.
    @State private var needsFull = false
    /// The address whose mail has loaded once: a code after that is news.
    @State private var loadedFor: String?
    /// Made on this page: kept when a list fetched before it came back
    /// without it.
    @State private var made: [MaskedEmail] = []
    /// Discarded on this page: a list fetched before that doesn't bring them back.
    @State private var discarded: Set<String> = []
    /// Bumped when the current address expires, to redraw the page.
    @State private var expiredTick = 0

    private var current: MaskedEmail? {
        addresses?.first { $0.id == currentId } ?? addresses?.first
    }

    private var lifetime: TempLifetime { TempLifetime(rawValue: minutes) ?? .standard }

    /// The newest code sent to the current address.
    private var latestCode: (email: Email, code: String)? {
        for email in mails {
            if let code = code(in: email) { return (email, code) }
        }
        return nil
    }

    private func code(in email: Email) -> String? {
        VerificationCode.find(in: email) ?? bodyCodes[email.id]
    }

    var body: some View {
        let _ = expiredTick
        let now = Date()
        let others = (addresses ?? []).filter { $0.id != current?.id && !$0.isExpired(at: now) }
        List {
            if let error {
                Section {
                    StatusCard(color: .red, title: "出错了", detail: error)
                        .listRowBackground(Color.red.opacity(0.12))
                }
            }
            Section {
                card
            }
            Section {
                Picker("有效期", selection: $minutes) {
                    ForEach(TempLifetime.allCases) { option in
                        Text(option.title).tag(option.rawValue)
                    }
                }
                .pickerStyle(.menu)
            } footer: {
                Text("新地址能用多久。到期后发到那里的邮件会被退回，地址一小时后自动清掉。")
            }
            if let current {
                Section("收到的邮件") {
                    if mails.isEmpty {
                        HStack(spacing: 12) {
                            if !current.isExpired() { ProgressView() }
                            Text(current.isExpired() ? "没有收到邮件" : "等邮件中，发到这个地址的会出现在这里")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(mails, id: \.id) { mail in
                            mailRow(mail)
                        }
                    }
                }
            }
            if !others.isEmpty {
                Section("其他还能用的地址") {
                    ForEach(others) { address in
                        Button {
                            Feedback.selection()
                            currentId = address.id
                            mails = []
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(address.email)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .foregroundStyle(Color.primary)
                                if let expiresAt = address.expiresAt {
                                    Text(MaskedText.remaining(until: expiresAt, now: now))
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .swipeActions {
                            Button("作废", role: .destructive) { discard(address) }
                        }
                    }
                }
            }
        }
        .toolbar {
            if current != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await make() }
                    } label: {
                        Label("换一个", systemImage: "arrow.clockwise")
                    }
                    .disabled(isMaking)
                    .accessibilityIdentifier("new-temp-mail")
                }
            }
        }
        .overlay {
            if addresses == nil && error == nil { ProgressView() }
        }
        .navigationDestination(item: $reading) { _ in
            if let mail = opened {
                ThreadView(
                    account: account, email: mail,
                    mailboxId: mail.mailboxIds.first(where: \.value)?.key ?? account.inbox?.id ?? "",
                    compose: { composing = $0 },
                    close: { reading = nil })
                .hidesTabBarWhenCompact()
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
        .task { await load() }
        .refreshable {
            await load()
            await loadMail(full: true)
        }
        .task(id: current?.id) {
            // Pushes say when mail changes; this covers the moments without
            // them, asking only for what came after the newest one seen.
            await loadMail(full: true)
            while !Task.isCancelled {
                guard let current, !current.isExpired(), !account.needsSignIn else { return }
                try? await Task.sleep(for: .seconds(15))
                if Task.isCancelled { return }
                await loadMail(full: false)
            }
        }
        .task {
            // Other addresses' "还剩 …" and their expiry.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                expiredTick += 1
            }
        }
        .task(id: current?.expiresAt) {
            // Show the address as expired the moment it is.
            guard let expiresAt = current?.expiresAt, expiresAt > Date() else { return }
            try? await Task.sleep(for: .seconds(expiresAt.timeIntervalSinceNow + 0.5))
            if !Task.isCancelled { expiredTick += 1 }
        }
        .onChange(of: account.mailChanges) {
            // Something moved or went: look at all of it again.
            Task { await loadMail(full: true) }
        }
    }

    // MARK: Card

    @ViewBuilder
    private var card: some View {
        if let current {
            VStack(alignment: .leading, spacing: 14) {
                Text(current.email)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(current.isExpired() ? Color.secondary : Color.primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("temp-mail-address")
                countdown(current)
                if let latest = latestCode, !current.isExpired() {
                    codeBlock(latest.code)
                }
                if current.isExpired() {
                    bigButton("生成新地址", systemImage: "plus", busy: true) { Task { await make() } }
                } else {
                    bigButton(
                        copied == current.email ? "已拷贝" : "拷贝地址",
                        systemImage: copied == current.email ? "checkmark" : "doc.on.doc",
                        prominent: latestCode == nil
                    ) {
                        copy(current.email)
                    }
                }
            }
            .padding(.vertical, 8)
            .contextMenu {
                Button {
                    copy(current.email)
                } label: {
                    Label("拷贝地址", systemImage: "doc.on.doc")
                }
                Button(role: .destructive) {
                    discard(current)
                } label: {
                    Label("作废这个地址", systemImage: "trash")
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 14) {
                Text("一个随机地址，拿去注册、收验证码，到期自动失效。对方看不到你的真实地址。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                bigButton("生成临时邮箱", systemImage: "wand.and.stars", busy: true) { Task { await make() } }
                    .accessibilityIdentifier("make-temp-mail")
            }
            .padding(.vertical, 8)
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
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(left > 0 ? "还能用" : "已过期，发到这里的邮件会被退回")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if left > 0 {
                            Text(MaskedText.countdown(until: expiresAt, now: now))
                                .font(.subheadline.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(urgent ? Color.orange : Color.accentColor)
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

    /// The newest code, big, with its own button: the thing to copy now.
    private func codeBlock(_ code: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("验证码")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text(code)
                    .font(.system(size: 34, weight: .bold))
                    .monospacedDigit()
                    .textSelection(.enabled)
                    .accessibilityIdentifier("temp-mail-code")
            }
            bigButton(
                copied == code ? "已拷贝" : "拷贝验证码",
                systemImage: copied == code ? "checkmark" : "doc.on.doc"
            ) {
                copy(code, isCode: true)
            }
        }
        .transition(.opacity)
    }

    /// `busy`: a button that makes an address, spinning while it does.
    /// Copy buttons stay as they are meanwhile.
    private func bigButton(
        _ title: String, systemImage: String, prominent: Bool = true, busy: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        let spinning = busy && isMaking
        return Group {
            if prominent {
                Button(action: action) { buttonLabel(title, systemImage: systemImage, spinning: spinning) }
                    .buttonStyle(.borderedProminent)
            } else {
                Button(action: action) { buttonLabel(title, systemImage: systemImage, spinning: spinning) }
                    .buttonStyle(.bordered)
            }
        }
        .buttonBorderShape(.capsule)
        .disabled(spinning)
    }

    private func buttonLabel(_ title: String, systemImage: String, spinning: Bool) -> some View {
        ZStack {
            Label(title, systemImage: systemImage).opacity(spinning ? 0 : 1)
            if spinning { ProgressView() }
        }
        .font(.body.weight(.semibold))
        .frame(maxWidth: .infinity, minHeight: 50)
    }

    // MARK: Mail

    private func mailRow(_ mail: Email) -> some View {
        let code = code(in: mail)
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
                    Button {
                        copy(code, isCode: true)
                    } label: {
                        Text(copied == code ? "已拷贝" : code)
                            .font(.subheadline.weight(.semibold))
                            .monospacedDigit()
                            .padding(.horizontal, 12)
                            .frame(minHeight: 34)
                            .background(Color.keelAccentSoft, in: Capsule())
                            .foregroundStyle(Color.accentColor)
                            // The capsule stays 34 high; the tap area is 44.
                            .padding(.vertical, 5)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // VoiceOver lands on the row, not the capsule inside it.
        .accessibilityAction(named: code.map { "拷贝验证码 \($0)" } ?? "拷贝地址") {
            if let code { copy(code, isCode: true) } else if let current { copy(current.email) }
        }
    }

    // MARK: Actions

    private func load() async {
        do {
            let all = try await service.maskedEmails()
            // Expired over an hour ago: nothing will arrive, and each one
            // counts against the server's limit. Only Keel's own.
            let stale = (try? await service.clearExpiredTemporaryAddresses(
                among: all, before: Date().addingTimeInterval(-3600))) ?? []
            // Switched off elsewhere: it takes no mail, so it is not offered.
            let fetched = all.filter {
                TempMail.isOurs($0) && $0.enable && !stale.contains($0.id) && !discarded.contains($0.id)
            }
            // Made here after this list was read: keep it. Anything the
            // server listed (cleared, switched off, or fine) it speaks for.
            made.removeAll { mine in all.contains { $0.id == mine.id } }
            let missing = made.filter { mine in addresses?.contains { $0.id == mine.id } != false }
            addresses = (fetched + missing)
                .sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
            error = nil
        } catch {
            self.error = MaskedText.message(for: error)
        }
    }

    /// `full`: everything since the address was made. Otherwise only what
    /// came after the newest mail already listed, added to the list.
    private func loadMail(full: Bool) async {
        if full { needsFull = true }
        let full = needsFull
        guard let current else {
            mails = []
            return
        }
        // Another address's mail (and code) never shows on this one's card.
        let fresh = loadedFor != current.id
        if fresh { mails = [] }
        let start = current.createdAt ?? (current.expiresAt ?? Date()).addingTimeInterval(-86_400)
        let since = full || fresh ? start : max(start, (mails.first?.receivedAt ?? start).addingTimeInterval(-1))
        mailGeneration += 1
        let generation = mailGeneration
        guard let found = try? await account.emails(to: current.email, since: since),
            generation == mailGeneration, current.id == self.current?.id
        else { return }
        if full { needsFull = false }
        let hadCode = latestCode?.code
        let merged: [Email]
        if full || fresh {
            merged = found
        } else {
            let known = Set(found.map(\.id))
            merged = (found + mails.filter { !known.contains($0.id) }).sorted { $0.receivedAt > $1.receivedAt }
        }
        withAnimation(Motion.standard) { mails = merged }
        if !fresh, let code = latestCode?.code, code != hadCode {
            Feedback.success()
        }
        loadedFor = current.id
        await findCodesInBodies()
    }

    /// A code past the 256 characters of the preview: read the whole text
    /// of the newest few mails that had none, once each.
    private func findCodesInBodies() async {
        let unread = mails.prefix(5).filter {
            VerificationCode.find(in: $0) == nil && !bodyChecked.contains($0.id)
        }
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

    private func make() async {
        guard !isMaking else { return }
        isMaking = true
        defer { isMaking = false }
        do {
            let made: MaskedEmail
            do {
                made = try await create()
            } catch MailError.rejected(let rejection) where rejection.type == "overQuota" {
                // Expired ones still count, even those not an hour old yet:
                // clear them all, then try once more.
                _ = try await service.clearExpiredTemporaryAddresses()
                await load()
                made = try await create()
            }
            self.made.append(made)
            withAnimation(Motion.standard) {
                addresses = [made] + (addresses ?? []).filter { $0.id != made.id }
                currentId = made.id
                mails = []
            }
            error = nil
            copy(made.email)
        } catch {
            Feedback.warning()
            self.error = MaskedText.message(for: error)
        }
    }

    private func create() async throws -> MaskedEmail {
        try await service.createMaskedEmail(
            description: TempMail.marker, expiresAt: lifetime.expiry(), prefix: TempMail.randomPrefix())
    }

    private func discard(_ address: MaskedEmail) {
        // The card may show it without it being picked (the newest is).
        let wasShown = current?.id == address.id
        discarded.insert(address.id)
        withAnimation(Motion.standard) {
            addresses?.removeAll { $0.id == address.id }
            if wasShown {
                currentId = nil
                mails = []
            }
        }
        Task {
            do {
                try await service.destroyMaskedEmail(address.id)
            } catch {
                // Still there: show it again, and why.
                discarded.remove(address.id)
                await load()
                self.error = MaskedText.message(for: error)
            }
        }
    }

    private func copy(_ text: String, isCode: Bool = false) {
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

// MARK: - Lasting addresses

/// Addresses that deliver here without showing the real one, kept for the
/// sites they were given to.
struct MaskedEmailsView: View {
    let account: AccountModel

    var body: some View {
        NavigationStack {
            ManagementGate(account: account, feature: "隐藏地址", systemImage: "eye.slash") { service in
                MaskedAddressList(service: service)
            }
            .navigationTitle("隐藏地址")
        }
    }
}

private struct MaskedAddressList: View {
    let service: MailService
    @State private var addresses: [MaskedEmail]?
    @State private var error: String?
    @State private var creating = false
    @State private var deleting: MaskedEmail?
    @State private var copiedId: String?
    /// Addresses whose switch is on its way to the server: one at a time,
    /// so a quick on-off-on can't land out of order.
    @State private var switching: Set<String> = []
    /// Deleted here: a list that was read before the delete landed
    /// doesn't bring them back.
    @State private var deleted: Set<String> = []

    var body: some View {
        let all = addresses ?? []
        List {
            if let error {
                Section {
                    StatusCard(color: .red, title: "出错了", detail: error)
                        .listRowBackground(Color.red.opacity(0.12))
                }
            }
            if !all.isEmpty {
                Section {
                    ForEach(all) { row($0) }
                } footer: {
                    Text("发到这些地址的邮件都进你的收件箱，对方看不到你的真实地址。轻点拷贝；不想再收就停用或删除。")
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    creating = true
                } label: {
                    Label("新建地址", systemImage: "plus")
                }
                .accessibilityIdentifier("new-masked-email")
            }
        }
        .overlay {
            if addresses == nil && error == nil {
                ProgressView()
            } else if addresses?.isEmpty == true && error == nil {
                EmptyState(
                    title: "还没有隐藏地址", systemImage: "eye.slash",
                    detail: "注册网站时用它代替真实地址，不想收了就停用。点右上角的 + 新建。")
            }
        }
        .confirmationDialog(
            "删除后，发到这个地址的邮件会被退回。", isPresented: Binding { deleting != nil } set: { if !$0 { deleting = nil } },
            titleVisibility: .visible, presenting: deleting
        ) { address in
            Button("删除 \(address.email)", role: .destructive) { delete(address) }
        }
        .sheet(isPresented: $creating, onDismiss: { Task { await load() } }) {
            NewMaskedEmailView(service: service)
        }
        .task { await load() }
        .refreshable { await load() }
    }

    private func row(_ address: MaskedEmail) -> some View {
        Button {
            copy(address)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(address.email)
                    .foregroundStyle(address.enable ? Color.primary : Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(detail(address))
                    .font(.footnote)
                    .foregroundStyle(copiedId == address.id ? Color.accentColor : Color.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("轻点拷贝地址")
        .swipeActions {
            Button("删除", role: .destructive) { deleting = address }
            Button(address.enable ? "停用" : "启用") { setEnabled(!address.enable, address) }
                .tint(address.enable ? .orange : .green)
                .disabled(switching.contains(address.id))
        }
        .contextMenu {
            Button {
                copy(address)
            } label: {
                Label("拷贝地址", systemImage: "doc.on.doc")
            }
            Button {
                setEnabled(!address.enable, address)
            } label: {
                Label(address.enable ? "停用" : "启用", systemImage: address.enable ? "pause.circle" : "play.circle")
            }
            .disabled(switching.contains(address.id))
            Button(role: .destructive) {
                deleting = address
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private func detail(_ address: MaskedEmail) -> String {
        if copiedId == address.id { return "已拷贝" }
        var parts = [address.description?.isEmpty == false ? address.description! : "未写用途"]
        if !address.enable { parts.append("已停用") }
        if let expiry = address.expiresAt {
            parts.append(address.isExpired() ? "已过期" : MaskedText.remaining(until: expiry))
        }
        return parts.joined(separator: " · ")
    }

    private func load() async {
        do {
            // Keel's own temporary ones live on their own tab; one made
            // elsewhere with an expiry shows here, with its time left.
            addresses = try await service.maskedEmails().filter {
                !TempMail.isOurs($0) && !deleted.contains($0.id)
            }
            error = nil
        } catch {
            self.error = MaskedText.message(for: error)
        }
    }

    private func copy(_ address: MaskedEmail) {
        Clipboard.copy(address.email)
        Feedback.success()
        copiedId = address.id
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if copiedId == address.id { copiedId = nil }
        }
    }

    private func setEnabled(_ enabled: Bool, _ address: MaskedEmail) {
        guard !switching.contains(address.id),
            let index = addresses?.firstIndex(where: { $0.id == address.id })
        else { return }
        addresses?[index].enable = enabled
        switching.insert(address.id)
        Feedback.selection()
        Task {
            defer { switching.remove(address.id) }
            do {
                try await service.setMaskedEmail(address.id, enabled: enabled)
            } catch {
                // Put the switch back as the server still has it, even when
                // a reload can't reach it.
                if let index = addresses?.firstIndex(where: { $0.id == address.id }) {
                    addresses?[index].enable = !enabled
                }
                await load()
                // After the reload, which clears the old error.
                self.error = MaskedText.message(for: error)
            }
        }
    }

    private func delete(_ address: MaskedEmail) {
        addresses?.removeAll { $0.id == address.id }
        deleted.insert(address.id)
        Task {
            do {
                try await service.destroyMaskedEmail(address.id)
                Feedback.success()
            } catch {
                deleted.remove(address.id)
                // It is back in the list: say why it still works.
                await load()
                self.error = MaskedText.message(for: error)
            }
        }
    }
}

/// What a new lasting address is for, then the address, already copied.
private struct NewMaskedEmailView: View {
    let service: MailService
    @State private var purpose = ""
    @State private var made: MaskedEmail?
    @State private var isWorking = false
    @State private var error: String?
    @State private var copied = false
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                if let error {
                    Section {
                        StatusCard(color: .red, title: "没能生成", detail: error)
                            .listRowBackground(Color.red.opacity(0.12))
                    }
                }
                if let made {
                    Section {
                        Text(made.email)
                            .font(.title3.weight(.semibold))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("masked-email-address")
                        Button {
                            copy(made)
                        } label: {
                            Label(copied ? "已拷贝" : "拷贝地址", systemImage: copied ? "checkmark" : "doc.on.doc")
                        }
                    } header: {
                        Text(made.description ?? "新地址")
                    } footer: {
                        Text("发到这里的邮件都进你的收件箱。不想再收就在列表里停用或删除。")
                    }
                } else {
                    Section {
                        TextField("用途", text: $purpose, prompt: Text("比如：淘宝、某个论坛"))
                            .focused($focused)
                            .submitLabel(.done)
                            .onSubmit { Task { await create() } }
                    } footer: {
                        Text("长期有效，适合注册要一直用的网站。用途只有你自己看得到。")
                    }
                    Section {
                        Button {
                            Task { await create() }
                        } label: {
                            ZStack {
                                Text("生成地址").opacity(isWorking ? 0 : 1)
                                if isWorking { ProgressView().tint(.white) }
                            }
                            .font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 50)
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .disabled(isWorking)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                        .accessibilityIdentifier("create-masked-email")
                    }
                }
            }
            .navigationTitle("新建隐藏地址")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { focused = true }
        }
        .interactiveDismissDisabled(isWorking)
    }

    private func create() async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            let address: MaskedEmail
            do {
                address = try await service.createMaskedEmail(description: purpose, expiresAt: nil)
            } catch MailError.rejected(let rejection) where rejection.type == "overQuota" {
                // Expired temporary addresses still count: clear them, then
                // try once more.
                let cleared = try await service.clearExpiredTemporaryAddresses()
                guard !cleared.isEmpty else {
                    throw MailError.rejected(rejection)
                }
                address = try await service.createMaskedEmail(description: purpose, expiresAt: nil)
            }
            made = address
            error = nil
            copy(address)
        } catch {
            Feedback.warning()
            self.error = MaskedText.message(for: error)
        }
    }

    private func copy(_ address: MaskedEmail) {
        Clipboard.copy(address.email)
        copied = true
        Feedback.success()
    }
}
