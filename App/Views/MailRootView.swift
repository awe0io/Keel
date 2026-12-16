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
    /// The toolbar button it zooms out of, when it has one.
    var zoomSource: String?
}

/// The email in the reader and the mailbox its actions apply to: for a
/// search result, a mailbox it is in rather than the one being listed.
struct OpenedEmail: Equatable {
    var email: Email
    var mailboxId: String
    /// Opened from a notification, not from a row: it stays open when the
    /// list changes without it (it may never have been on the page).
    var fromOutside = false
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
    /// The composer grows out of the bottom bar's button.
    @Namespace private var sheetZoom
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
                selection: $selectedMailbox, showsSettings: $showsSettings)
        } content: {
            if let mailboxId = currentMailbox {
                MessageListView(
                    account: account, mailboxId: mailboxId, selection: $selectedEmail, opened: $opened,
                    searchRequested: $searchRequested, revealRequest: $revealRequest, compose: { composing = $0 }
                )
                .id(mailboxId)
            } else if let error = account.connectionError {
                EmptyState(title: String(localized: "连不上服务器"), systemImage: "wifi.exclamationmark", detail: error)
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
                EmptyState(title: String(localized: "没有选中邮件"), systemImage: "envelope")
            }
        }
        .environment(\.sheetZoom, sheetZoom)
        .sheet(item: $composing) { request in
            ComposeView(account: account, request: request)
                .zoomed(from: request.zoomSource, in: sheetZoom)
        }
        .sheet(isPresented: $showsSettings) {
            SettingsView(account: account)
                .presentationSizing(.page)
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
            if showsSettings {
                showsSettings = false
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
                composing = ComposeRequest(title: String(localized: "新邮件"), message: account.newMessage())
            case .search:
                showInbox()
                searchRequested = true
            case .inbox:
                showInbox()
            case .email(_, let id):
                await open(id)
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
    /// A notification's message may not be the one its conversation shows
    /// in the list (the list has one row a conversation), or not be on the
    /// page at all: then it is read from the server, once connected.
    private func open(_ id: String) async {
        var found = account.inbox.flatMap { account.page($0.id) }?.emails.first { $0.id == id }
        if found == nil { found = await account.fetchEmail(id) }
        guard let inbox = account.inbox?.id, let email = found else { return showInbox() }
        let mailbox = email.mailboxIds[inbox] == true ? inbox : (account.home(of: email) ?? inbox)
        // The list's row for its conversation, to mark as selected.
        let row = account.page(inbox)?.emails.first { $0.threadId == email.threadId }?.id
        revealRequest = row
        opened = OpenedEmail(email: email, mailboxId: mailbox, fromOutside: row == nil)
        selectedEmail = row ?? id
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
        // The account's one store: two windows (iPad) share it, not poll
        // twice (#73).
        _tempMail = State(initialValue: account.tempMailStore())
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
                            // Only this one: a newer toast stays.
                            guard account.toast?.id == toast.id else { return }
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
            // Only while on screen: in the background it would keep waking
            // the radio for nothing.
            .task(id: "\(account.service != nil)-\(account.features.management)-\(scenePhase == .active)") {
                guard account.service != nil, account.features.management, scenePhase == .active else { return }
                await tempMail.load()
                await tempMail.loadMail(full: true)
                var ticks = 0
                while !Task.isCancelled, !account.needsSignIn {
                    try? await Task.sleep(for: .seconds(15))
                    if Task.isCancelled { return }
                    // Another window on screen looked just now.
                    guard tempMail.claimPoll() else { continue }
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
                // Something moved or went: look at all of it again. With only
                // expired addresses nothing new can come, unless their
                // mail is on screen.
                guard !tempMail.live.isEmpty || showsTempMail else { return }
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

    private var widgetSnapshot: WidgetSnapshot { account.widgetSnapshot }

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
            // And for its management access to be checked: the cached
            // features may say yes for a grant since taken away (#73).
            while account.service == nil || !account.managementChecked, tries < 50 {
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
    @Environment(AppModel.self) private var app
    @State private var reauthenticating = false
    @State private var addingAccount = false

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
                    StatusCard(color: .red, title: String(localized: "登录已失效"), detail: String(localized: "密码改了或授权被撤销，请重新登录。"))
                    // Not a sign-out: the drafts kept on this device stay.
                    Button("重新登录") { reauthenticating = true }
                }
            } else if let error = account.connectionError {
                Section {
                    StatusCard(color: .red, title: String(localized: "连不上服务器"), detail: error)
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
        }
        .navigationTitle("邮箱")
        .refreshable { await account.pullToRefresh() }
        .sheet(isPresented: $reauthenticating) {
            SignInView(existing: account.config)
        }
        .sheet(isPresented: $addingAccount) {
            SignInView(adding: true)
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                accountMenu
            }
            // A plain sheet, not a zoom out of the button: pulled down, it
            // flew back up to the corner, against the hand (the user).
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

    /// Sent and Trash keep their unread mail to themselves: no count shown
    /// or read out.
    private var unread: Int? {
        let count = node.mailbox.unreadEmails
        guard count > 0, node.mailbox.role != "sent", node.mailbox.role != "trash" else { return nil }
        return count
    }

    var body: some View {
        HStack {
            Label(node.title, systemImage: node.symbol)
                .padding(.leading, CGFloat(node.depth) * 16)
            Spacer()
            if let unread {
                Text("\(unread)")
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(unread.map { String(localized: "\($0) 封未读") } ?? "")
    }
}
