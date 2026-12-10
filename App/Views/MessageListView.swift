import JMAP
import KeelCore
import SwiftUI

struct MessageListView: View {
    let account: AccountModel
    let mailboxId: String
    @Binding var selection: String?
    @Binding var opened: OpenedEmail?
    let compose: (ComposeRequest) -> Void

    @State private var query = ""
    @State private var results: EmailPage?
    /// The text `results` are for, to fetch more of them.
    @State private var searchedText = ""
    @State private var isSearching = false
    @State private var isSearchingMore = false
    /// Bumped by every search and by clearing the field; answers to an
    /// older one are dropped.
    @State private var searchGeneration = 0

    private var mailbox: Mailbox? { account.mailbox(id: mailboxId) }
    private var page: EmailPage? { results ?? account.page(mailboxId) }
    private var rows: [Email] { page?.emails ?? [] }
    private var isOutgoing: Bool { mailbox?.role == "sent" || mailbox?.role == "drafts" }
    /// Drafts that have not reached the server yet, on top of Drafts.
    private var pending: [PendingDraft] {
        mailbox?.role == "drafts" && results == nil ? account.pendingDrafts.reversed() : []
    }

    var body: some View {
        List(selection: $selection) {
            if !pending.isEmpty {
                Section("还没存到服务器") {
                    ForEach(pending) { draft in
                        Button {
                            Feedback.selection()
                            compose(
                                ComposeRequest(
                                    title: "草稿", message: draft.message, draftId: draft.replacing, pendingId: draft.id))
                        } label: {
                            PendingDraftRow(draft: draft)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            ForEach(rows) { email in
                row(email)
                    .swipeActions(edge: .leading) { leadingActions(email) }
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) { trailingActions(email) }
                    .contextMenu { menu(email) }
                    .onAppear {
                        guard email.id == rows.last?.id else { return }
                        if results == nil {
                            Task { await account.loadMore(mailboxId) }
                        } else {
                            Task { await searchMore() }
                        }
                    }
            }
            if page?.hasMore == true {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
                .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .overlay { emptyState }
        .navigationTitle(mailbox.map(MailboxTree.title(for:)) ?? "")
        .searchable(text: $query, prompt: "搜索全部邮件")
        .onSubmit(of: .search) { Task { await search() } }
        .onChange(of: query) {
            guard query.isEmpty else { return }
            searchGeneration += 1
            results = nil
            isSearching = false
        }
        .refreshable {
            if results != nil { await search() } else { await account.pullToRefresh(mailboxId) }
        }
        .task {
            account.beginShowing(mailboxId)
            await account.refreshList(mailboxId)
        }
        .onDisappear { account.endShowing(mailboxId) }
        .onChange(of: selection) {
            guard let email = rows.first(where: { $0.id == selection }) else {
                opened = nil
                return
            }
            opened = OpenedEmail(email: email, mailboxId: context(email))
            Feedback.selection()
        }
        .onChange(of: rows) {
            // The open email left this list (archived, deleted): close it.
            if let selection, !rows.contains(where: { $0.id == selection }), results == nil {
                self.selection = nil
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .bottomBar) {
                Spacer()
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    // The bottom bar squeezed it to "更…".
                    .fixedSize()
                Spacer()
                Button {
                    compose(ComposeRequest(title: "新邮件", message: account.newMessage()))
                } label: {
                    Label("写邮件", systemImage: "square.and.pencil")
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let undo = account.undo {
                UndoBar(title: undo.title) { account.performUndo() }
            }
        }
        .animation(Motion.standard, value: account.undo?.id)
    }

    private var status: String {
        if isSearching { return "正在搜索…" }
        if let results { return results.emails.isEmpty ? "" : "找到 \(results.total ?? results.emails.count) 封" }
        if account.isLoading(mailboxId) { return "正在检查新邮件…" }
        if account.connectionError != nil { return "离线" }
        if let lastSync = account.lastSync {
            return "更新于 " + MailDateFormatter.listString(for: lastSync)
        }
        return ""
    }

    @ViewBuilder
    private var emptyState: some View {
        if rows.isEmpty, pending.isEmpty, !account.isLoading(mailboxId), !isSearching {
            if results != nil {
                EmptyState(title: "没有找到", systemImage: "magnifyingglass", detail: "换个关键词试试。")
            } else if page != nil {
                switch mailbox?.role {
                case "inbox": EmptyState(title: "收件箱是空的", systemImage: "tray", detail: "新邮件会出现在这里。")
                case "junk": EmptyState(title: "没有垃圾邮件", systemImage: "xmark.bin", detail: "Stalwart 拦下的邮件会放在这里。")
                case "trash": EmptyState(title: "废纸篓是空的", systemImage: "trash")
                default: EmptyState(title: "这里没有邮件", systemImage: "tray")
                }
            }
        }
    }

    private func search() async {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        searchGeneration += 1
        let generation = searchGeneration
        isSearching = true
        do {
            let found = try await account.search(text)
            guard generation == searchGeneration else { return }
            results = found
            searchedText = text
        } catch {
            guard generation == searchGeneration else { return }
            account.show(error)
        }
        isSearching = false
    }

    /// The next page of results, when the last one comes into view.
    private func searchMore() async {
        guard let current = results, current.hasMore, !isSearchingMore else { return }
        let generation = searchGeneration
        isSearchingMore = true
        defer { isSearchingMore = false }
        do {
            let next = try await account.search(searchedText, position: current.position + current.emails.count)
            // Cleared, or a new search replaced these meanwhile. Merged into
            // the results as they are now: a flag set meanwhile stays.
            guard generation == searchGeneration, var merged = results else { return }
            let known = Set(merged.emails.map(\.id))
            merged.emails += next.emails.filter { !known.contains($0.id) }
            merged.threadCounts.merge(next.threadCounts) { _, new in new }
            merged.total = next.total
            results = merged
        } catch {
            account.show(error)
        }
    }

    /// Where an action on this row applies: the list's mailbox, or for a
    /// search result a mailbox the email is in.
    private func context(_ email: Email) -> String {
        if results == nil || email.isIn(mailboxId) { return mailboxId }
        return email.mailboxIds.keys.sorted().first ?? mailboxId
    }

    /// Drafts open in the composer, everything else in the reader.
    @ViewBuilder
    private func row(_ email: Email) -> some View {
        let content = MessageRow(
            email: email, threadCount: page?.threadCounts[email.threadId] ?? 1,
            showsRecipients: isOutgoing && results == nil)
        if email.isDraft {
            Button {
                Feedback.selection()
                Task { await resume(email) }
            } label: {
                content.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            content.tag(email.id)
        }
    }

    private func resume(_ draft: Email) async {
        do {
            guard let full = try await account.fullEmail(draft.id) else { return }
            // Text the server would not hand over in full: keep the original
            // and save edits as a new draft instead of replacing it.
            compose(
                ComposeRequest(
                    title: "草稿", message: account.resume(full), draftId: full.hasTruncatedBody ? nil : full.id))
        } catch {
            account.show(error)
        }
    }

    /// Search results are this view's own copy, so changes go there too.
    private func updateResults(threadId: String, _ change: (inout Email) -> Void) {
        guard var current = results else { return }
        for index in current.emails.indices where current.emails[index].threadId == threadId {
            change(&current.emails[index])
        }
        results = current
    }

    private func setSeen(_ seen: Bool, _ email: Email) {
        guard account.setSeen(seen, threadOf: email, in: context(email)) else { return }
        updateResults(threadId: email.threadId) { $0.keywords[Keyword.seen] = seen ? true : nil }
    }

    private func setFlagged(_ flagged: Bool, _ email: Email) {
        guard account.setFlagged(flagged, email) else { return }
        updateResults(threadId: email.threadId) { $0.keywords[Keyword.flagged] = flagged ? true : nil }
    }

    /// Search results are this view's own copy: the thread leaves it now,
    /// and the search runs again once the server has the change, so the rows
    /// carry the mailboxes they are in by then.
    private func afterAction(_ email: Email, _ action: Task<Void, Never>?) {
        guard var current = results else { return }
        current.emails.removeAll { $0.threadId == email.threadId }
        results = current
        // Nil: deleting from Trash, final once the undo bar is gone.
        guard let action else { return }
        Task {
            await action.value
            await search()
        }
    }

    @ViewBuilder
    private func leadingActions(_ email: Email) -> some View {
        Button {
            setSeen(!email.isSeen, email)
        } label: {
            Label(email.isSeen ? "未读" : "已读", systemImage: email.isSeen ? "envelope.badge" : "envelope.open")
        }
        .tint(.blue)
        Button {
            setFlagged(!email.isFlagged, email)
        } label: {
            Label(email.isFlagged ? "取消旗标" : "旗标", systemImage: email.isFlagged ? "flag.slash" : "flag")
        }
        .tint(.orange)
    }

    @ViewBuilder
    private func trailingActions(_ email: Email) -> some View {
        let source = context(email)
        let role = account.mailbox(id: source)?.role
        if role != "archive" && role != "trash" {
            Button {
                afterAction(email, account.archive(email, from: source))
            } label: {
                Label("归档", systemImage: "archivebox")
            }
            .tint(.purple)
        }
        Button(role: .destructive) {
            afterAction(email, account.trash(email, from: source))
        } label: {
            Label("删除", systemImage: "trash")
        }
    }

    @ViewBuilder
    private func menu(_ email: Email) -> some View {
        let source = context(email)
        let role = account.mailbox(id: source)?.role
        Button {
            setSeen(!email.isSeen, email)
        } label: {
            Label(email.isSeen ? "标为未读" : "标为已读", systemImage: email.isSeen ? "envelope.badge" : "envelope.open")
        }
        Button {
            setFlagged(!email.isFlagged, email)
        } label: {
            Label(email.isFlagged ? "取消旗标" : "加旗标", systemImage: "flag")
        }
        MoveMenu(account: account, current: source) { target in
            afterAction(email, account.move(email, from: source, to: target))
        }
        Divider()
        if role == "junk" {
            Button {
                afterAction(email, account.markNotJunk(email, from: source))
            } label: {
                Label("不是垃圾邮件", systemImage: "tray.and.arrow.up")
            }
        } else {
            Button {
                afterAction(email, account.markJunk(email, from: source))
            } label: {
                Label("标记为垃圾邮件", systemImage: "xmark.bin")
            }
        }
        if role != "archive" {
            Button {
                afterAction(email, account.archive(email, from: source))
            } label: {
                Label("归档", systemImage: "archivebox")
            }
        }
        Button(role: .destructive) {
            afterAction(email, account.trash(email, from: source))
        } label: {
            Label("删除", systemImage: "trash")
        }
    }
}

/// A draft kept on the device until the server has it.
private struct PendingDraftRow: View {
    let draft: PendingDraft

    var body: some View {
        let names = draft.message.to.map(\.displayName)
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(names.isEmpty ? "无收件人" : "发给 " + names.joined(separator: "、"))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(MailDateFormatter.listString(for: draft.savedAt))
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Text(draft.message.subject.isEmpty ? "无主题" : draft.message.subject)
                .font(.subheadline)
                .lineLimit(1)
        }
        // Lines up with the text of the rows below (unread dot + spacing).
        .padding(.leading, 18)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// "移动到…" with the mailboxes as a system menu.
struct MoveMenu: View {
    let account: AccountModel
    let current: String?
    let move: (Mailbox) -> Void

    var body: some View {
        Menu {
            ForEach(MailboxTree.moveTargets(account.mailboxes, excluding: current)) { node in
                Button {
                    move(node.mailbox)
                } label: {
                    Label(node.title, systemImage: node.symbol)
                }
            }
        } label: {
            Label("移动到…", systemImage: "folder")
        }
    }
}

struct MessageRow: View {
    let email: Email
    let threadCount: Int
    let showsRecipients: Bool

    private var sender: String {
        if showsRecipients {
            let names = (email.to ?? []).map(\.displayName)
            return names.isEmpty ? "无收件人" : "发给 " + names.joined(separator: "、")
        }
        return email.from?.first?.displayName ?? "无发件人"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(email.isSeen ? Color.clear : Color.accentColor)
                .frame(width: 10, height: 10)
                .padding(.top, 6)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(sender)
                        .font(.body.weight(email.isSeen ? .regular : .semibold))
                        .lineLimit(1)
                    if threadCount > 1 {
                        Text("\(threadCount)")
                            .font(.subheadline)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    if email.isFlagged {
                        Image(systemName: "flag.fill").font(.caption).foregroundStyle(.orange)
                    }
                    if email.hasAttachment {
                        Image(systemName: "paperclip").font(.caption).foregroundStyle(.secondary)
                    }
                    Text(MailDateFormatter.listString(for: email.receivedAt))
                        .font(.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Text(email.subject?.isEmpty == false ? email.subject! : "无主题")
                    .font(.subheadline)
                    .lineLimit(1)
                if let preview = email.preview?.trimmingCharacters(in: .whitespacesAndNewlines), !preview.isEmpty {
                    Text(preview)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityValue(
            [email.isSeen ? nil : "未读", email.isFlagged ? "旗标" : nil, email.hasAttachment ? "有附件" : nil]
                .compactMap { $0 }.joined(separator: "，"))
    }
}
