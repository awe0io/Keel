import JMAP
import KeelCore
import SwiftUI

/// A message to open in the compose sheet.
struct ComposeRequest: Identifiable {
    let id = UUID()
    var title: String
    var message: OutgoingMessage
    /// The server draft this replaces when saved or sent.
    var draftId: String?
    /// The device copy this continues (a draft that never reached the server).
    var pendingId: UUID?
}

/// The email in the reader and the mailbox its actions apply to: for a
/// search result, a mailbox it is in rather than the one being listed.
struct OpenedEmail: Equatable {
    var email: Email
    var mailboxId: String
}

/// Mailboxes → list → reader, three columns on iPad and a stack on iPhone.
struct MailRootView: View {
    let account: AccountModel
    let tempMail: TempMailStore
    let openTempMail: () -> Void
    /// Opens the temporary addresses and makes one (the quick action).
    let makeTempAddress: () -> Void
    /// From the widget or a quick action; taken and cleared here.
    @Binding var link: AppLink?
    @State private var selectedMailbox: String?
    @State private var selectedEmail: String?
    @State private var opened: OpenedEmail?
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// iPhone opens on the mailboxes; a tap on one lists it.
    @State private var compactColumn: NavigationSplitViewColumn = .sidebar
    @State private var composing: ComposeRequest?
    @State private var showsSettings = false
    @State private var showsAdmin = false
    @Environment(\.sceneSession) private var sceneSession
    @State private var searchRequested = false
    /// A message from the widget the list must not hide (search, filter).
    @State private var revealRequest: String?
    /// The mailbox is being picked to show a message opened with it: its
    /// change leaves that message open.
    @State private var keepsOpened = false

    private var currentMailbox: String? { selectedMailbox ?? account.inbox?.id }

    var body: some View {
        NavigationSplitView(preferredCompactColumn: $compactColumn) {
            MailboxListView(
                account: account, tempMail: tempMail, openTempMail: openTempMail,
                selection: $selectedMailbox, showsSettings: $showsSettings, showsAdmin: $showsAdmin)
        } content: {
            if let mailboxId = currentMailbox {
                MessageListView(
                    account: account, mailboxId: mailboxId, selection: $selectedEmail, opened: $opened,
                    searchRequested: $searchRequested, revealRequest: $revealRequest, compose: { composing = $0 }
                )
                .id(mailboxId)
            } else if let error = account.connectionError {
                EmptyState(title: "连不上服务器", systemImage: "wifi.exclamationmark", detail: error)
            } else {
                ProgressView()
            }
        } detail: {
            if let reading = opened {
                ThreadView(
                    account: account, email: reading.email, mailboxId: reading.mailboxId,
                    compose: { composing = $0 },
                    close: {
                        selectedEmail = nil
                        opened = nil
                    }
                )
                .id(reading.email.threadId)
            } else {
                EmptyState(title: "没有选中邮件", systemImage: "envelope")
            }
        }
        .sheet(item: $composing) { request in
            ComposeView(account: account, request: request)
        }
        .sheet(isPresented: $showsSettings) {
            SettingsView(account: account)
        }
        .onChange(of: selectedMailbox) {
            // Not a message opened with it (from the widget).
            if keepsOpened {
                keepsOpened = false
                return
            }
            selectedEmail = nil
            opened = nil
            revealRequest = nil
        }
        .onChange(of: link, initial: true) { openLink() }
        .task(id: account.inbox?.id) {
            // iPad lists the inbox beside the mailboxes. On iPhone a selected
            // mailbox would push its list over them.
            guard sizeClass == .regular else { return }
            if selectedMailbox == nil, let inbox = account.inbox?.id { selectedMailbox = inbox }
        }
    }

    // MARK: Links

    private func openLink() {
        guard let link else { return }
        self.link = nil
        Task {
            // A sheet over the mail would hide what opens (or block another
            // sheet). Not the composer, nor signing in: what is being
            // written stays.
            if showsSettings || showsAdmin {
                showsSettings = false
                showsAdmin = false
                // Let the dismissal start, then see it through.
                try? await Task.sleep(for: .milliseconds(100))
            }
            await Presentation.waitForDismissals(in: sceneSession)
            // Not over a sheet left open (composer, signing in): it would not
            // show, and the composer's message stays.
            if link == .compose || link == .newTempAddress, composing != nil || Presentation.showsSheet(in: sceneSession) {
                return
            }
            switch link {
            case .compose:
                composing = ComposeRequest(title: "新邮件", message: account.newMessage())
            case .search:
                showInbox()
                searchRequested = true
            case .inbox:
                showInbox()
            case .email(_, let id):
                open(id)
            case .newTempAddress:
                makeTempAddress()
            }
        }
    }

    /// The inbox's list, with nothing open over it.
    private func showInbox() {
        guard let inbox = account.inbox?.id else { return }
        // One left from a message opened while the list was off screen
        // would close the search field this may open.
        revealRequest = nil
        if selectedMailbox != inbox {
            selectedMailbox = inbox
        } else {
            selectedEmail = nil
            opened = nil
        }
        compactColumn = .content
    }

    /// A message from the widget: it lists the inbox's first page, so it is
    /// there unless it went since. Then the inbox opens instead. Opened
    /// here, not by the list, which iPhone may not show on the way; the
    /// list only drops a search or filter that would hide it.
    private func open(_ id: String) {
        guard let inbox = account.inbox?.id,
            let email = account.page(inbox)?.emails.first(where: { $0.id == id })
        else { return showInbox() }
        revealRequest = id
        opened = OpenedEmail(email: email, mailboxId: inbox)
        selectedEmail = id
        if selectedMailbox != inbox {
            keepsOpened = true
            selectedMailbox = inbox
        }
        compactColumn = .detail
    }
}

/// The account's mail, with what keeps the account alive (push, badge,
/// toasts) and its temporary addresses, which are looked after here from
/// the start: their mail leaves the inbox as it arrives.
struct AccountRootView: View {
    let account: AccountModel
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    /// This window, for the account's count of windows in the foreground.
    @State private var sceneId = UUID()
    /// The temporary addresses and their mail. The view is made again for
    /// another account, so another account's never show.
    @State private var tempMail: TempMailStore
    @State private var showsTempMail = false
    /// A link (widget, quick action) for the mail views to open.
    @State private var mailLink: AppLink?
    @Environment(\.sceneSession) private var sceneSession

    init(account: AccountModel) {
        self.account = account
        _tempMail = State(initialValue: TempMailStore(account: account))
    }

    var body: some View {
        MailRootView(
            account: account, tempMail: tempMail, openTempMail: { showsTempMail = true },
            makeTempAddress: makeTempAddress, link: $mailLink
        )
            .overlay(alignment: .top) {
                VStack(spacing: 8) {
                    if let toast = account.toast {
                        ToastView(toast: toast) {
                            withAnimation(Motion.standard) { account.toast = nil }
                        }
                    }
                    // The sheet lists the code already.
                    if let arrived = tempMail.arrived, !showsTempMail {
                        CodeBanner(store: tempMail, arrived: arrived)
                    }
                }
            }
            .animation(Motion.standard, value: account.toast)
            .animation(Motion.standard, value: tempMail.arrived)
            .sheet(isPresented: $showsTempMail) {
                TempMailView(account: account, store: tempMail)
                    .presentationDetents([.fraction(0.72), .fraction(0.94)])
                    .presentationDragIndicator(.visible)
            }
            .onChange(of: showsTempMail) {
                tempMail.isShowingAddresses = showsTempMail
                if showsTempMail { tempMail.dismissArrived() }
            }
            .task(id: account.service != nil && account.features.management) {
                guard account.service != nil, account.features.management else { return }
                await tempMail.load()
                await tempMail.loadMail(full: true)
                var ticks = 0
                while !Task.isCancelled, !account.needsSignIn {
                    try? await Task.sleep(for: .seconds(15))
                    if Task.isCancelled { return }
                    ticks += 1
                    tempMail.bumpTick()
                    // Pushes say when mail changes; this covers the moments
                    // without them. Nothing to wait for once all have expired.
                    if !tempMail.live.isEmpty { await tempMail.loadMail(full: false) }
                    // Another device may have made or dropped some.
                    if ticks % 4 == 0 { await tempMail.load() }
                }
            }
            .onChange(of: account.mailChanges) {
                // Something moved or went: look at all of it again.
                Task { await tempMail.loadMail(full: true) }
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                account.setActive(phase == .active, scene: sceneId)
            }
            .onDisappear { account.setActive(false, scene: sceneId) }
            .task(id: app.shouldRequestNotifications) {
                if app.shouldRequestNotifications {
                    await app.requestNotificationsAfterSignIn()
                }
            }
            .onChange(of: account.inbox?.unreadEmails, initial: true) {
                Task { await app.syncBadge() }
            }
            // The inbox's first page is kept current whichever list is on
            // screen (iPhone opens on the mailboxes): the widget shows it.
            .task(id: account.inbox?.id) {
                guard let inbox = account.inbox?.id else { return }
                account.beginShowing(inbox)
                await account.refreshList(inbox)
                while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
                account.endShowing(inbox)
            }
            .onChange(of: widgetSnapshot, initial: true) { _, snapshot in
                WidgetBridge.publish(snapshot)
            }
            .onChange(of: account.features.management || account.needsManagementGrant, initial: true) {
                _, hasTempMail in
                QuickActions.update(signedIn: true, tempMail: hasTempMail)
            }
            .onChange(of: AppActions.shared.pending, initial: true) { takeLink() }
            .onChange(of: sceneSession) { takeLink() }
    }

    private var widgetSnapshot: WidgetSnapshot {
        WidgetSnapshot(
            accountId: account.config.id, accountEmail: account.config.email, inbox: account.inbox,
            page: account.inbox.flatMap { account.page($0.id) })
    }

    /// Takes a link meant for this account (`RootView` switches accounts
    /// first) and hands it to the mail views, which close their own sheets
    /// first; this one is closed here.
    private func takeLink() {
        let actions = AppActions.shared
        guard let pending = actions.pending, pending.isFor(scene: sceneSession) else { return }
        let link = pending.link
        guard link.account == nil || link.account == account.config.id else { return }
        actions.pending = nil
        // Already showing the addresses: make one there, unless something
        // is over them (a composer opened from their mail).
        if link == .newTempAddress, showsTempMail {
            if Presentation.presented(in: sceneSession).count <= 1 { makeTempAddress() }
            return
        }
        Task {
            if showsTempMail {
                showsTempMail = false
                try? await Task.sleep(for: .milliseconds(100))
            }
            mailLink = link
        }
    }

    /// Opens the temporary addresses and makes one, copied.
    private func makeTempAddress() {
        showsTempMail = true
        Task {
            // Without the grant, the sheet says how to get it.
            guard account.features.management || !account.needsManagementGrant else { return }
            // Launched by the quick action: wait for the connection.
            var tries = 0
            while account.service == nil, tries < 50 {
                if account.needsSignIn || account.connectionError != nil { return }
                try? await Task.sleep(for: .milliseconds(200))
                tries += 1
            }
            guard account.features.management else { return }
            // Makes it and copies it; the sheet shows it, or what went wrong.
            await tempMail.make(lasting: .current)
        }
    }
}

struct MailboxListView: View {
    let account: AccountModel
    let tempMail: TempMailStore
    let openTempMail: () -> Void
    @Binding var selection: String?
    @Binding var showsSettings: Bool
    @Binding var showsAdmin: Bool
    @Environment(AppModel.self) private var app
    @State private var reauthenticating = false
    @State private var addingAccount = false
    @State private var grantingManagement = false

    var body: some View {
        let system = account.nodes.filter(\.isSystem)
        let showsTempMail = account.features.management || account.needsManagementGrant
        // The temporary addresses' folder: its mail is under their row, and
        // two rows called "临时邮箱" would only puzzle.
        let folders = account.nodes.filter {
            !$0.isSystem
                && !(showsTempMail && $0.depth == 0 && $0.mailbox.parentId == nil
                    && $0.mailbox.name == TempMail.folderName)
        }
        List(selection: $selection) {
            if account.needsSignIn {
                Section {
                    StatusCard(color: .red, title: "登录已失效", detail: "密码改了或授权被撤销，请重新登录。")
                        .listRowBackground(Color.red.opacity(0.12))
                    // Not a sign-out: the drafts kept on this device stay.
                    Button("重新登录") { reauthenticating = true }
                }
            } else if let error = account.connectionError {
                Section {
                    StatusCard(color: .orange, title: "连不上服务器", detail: error)
                        .listRowBackground(Color.orange.opacity(0.12))
                }
            }
            Section {
                ForEach(system) { node in
                    MailboxRow(node: node).tag(node.id)
                }
            } header: {
                // Which account these are, once there is more than one.
                if app.accounts.count > 1 {
                    Text(account.config.email).textCase(nil)
                }
            }
            if showsTempMail {
                Section {
                    TempMailEntryRow(account: account, store: tempMail, open: openTempMail)
                }
            }
            if !folders.isEmpty {
                Section("文件夹") {
                    ForEach(folders) { node in
                        MailboxRow(node: node).tag(node.id)
                    }
                }
            }
            // With the mailboxes, not before them (first sign-in) or after
            // them (launch, from the cache). Signed out, the card above says
            // what to do.
            let showsServer = !account.nodes.isEmpty && !account.needsSignIn
            if showsServer && account.features.management {
                Section {
                    Button {
                        showsAdmin = true
                    } label: {
                        Label("服务器管理", systemImage: "server.rack")
                            .foregroundStyle(Color.primary)
                    }
                }
            } else if showsServer && account.needsManagementGrant {
                Section {
                    Button {
                        grantingManagement = true
                    } label: {
                        Label("服务器管理", systemImage: "server.rack")
                            .foregroundStyle(Color.primary)
                    }
                    .accessibilityHint("要再授权一次")
                } footer: {
                    Text("要再授权一次：登录时 Keel 只请求了收发邮件的权限。")
                }
            }
        }
        .navigationTitle("邮箱")
        .refreshable { await account.pullToRefresh() }
        .sheet(isPresented: $reauthenticating) {
            SignInView(existing: account.config)
        }
        .sheet(isPresented: $addingAccount) {
            SignInView(adding: true)
        }
        .sheet(isPresented: $grantingManagement) {
            SignInView(existing: account.config, grantingManagement: true)
        }
        .sheet(isPresented: $showsAdmin) {
            Group {
                if let service = account.service {
                    AdminRootView(account: account, mail: service)
                } else {
                    // Shown from the cache before connecting: opens once
                    // the connection is up.
                    NavigationStack {
                        Group {
                            if account.needsSignIn {
                                EmptyState(
                                    title: "登录已失效", systemImage: "person.crop.circle.badge.exclamationmark",
                                    detail: "在“邮件”里重新登录后再用。")
                            } else if let error = account.connectionError {
                                EmptyState(title: "连不上服务器", systemImage: "wifi.exclamationmark", detail: error)
                            } else {
                                ProgressView()
                            }
                        }
                        .navigationTitle("服务器")
                        .navigationBarTitleDisplayMode(.inline)
                    }
                }
            }
            .presentationSizing(.page)
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                accountMenu
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showsSettings = true
                } label: {
                    Label("设置", systemImage: "gearshape")
                }
            }
        }
        .overlay {
            if account.nodes.isEmpty && account.connectionError == nil && !account.needsSignIn {
                ProgressView()
            }
        }
    }

    /// Switching accounts and adding one.
    private var accountMenu: some View {
        Menu {
            ForEach(app.accounts, id: \.config.id) { other in
                Button {
                    Feedback.selection()
                    app.select(other.config.id)
                } label: {
                    Label {
                        Text(other.config.email)
                        if let unread = other.inbox?.unreadEmails, unread > 0 {
                            Text("\(unread) 封未读")
                        }
                    } icon: {
                        Image(systemName: other === account ? "checkmark" : "person.crop.circle")
                    }
                }
            }
            Divider()
            Button {
                addingAccount = true
            } label: {
                Label("添加账号", systemImage: "plus")
            }
        } label: {
            Label("账号", systemImage: "person.crop.circle")
        }
    }
}

private struct MailboxRow: View {
    let node: MailboxNode

    var body: some View {
        HStack {
            Label(node.title, systemImage: node.symbol)
                .padding(.leading, CGFloat(node.depth) * 16)
            Spacer()
            if node.mailbox.unreadEmails > 0, node.mailbox.role != "sent", node.mailbox.role != "trash" {
                Text("\(node.mailbox.unreadEmails)")
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(node.mailbox.unreadEmails > 0 ? "\(node.mailbox.unreadEmails) 封未读" : "")
    }
}
