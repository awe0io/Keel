import JMAP
import KeelCore
import QuickLook
import SwiftUI

struct ThreadView: View {
    let account: AccountModel
    /// The list row that was opened (the newest email of the thread).
    let email: Email
    let mailboxId: String
    let compose: (ComposeRequest) -> Void
    let close: () -> Void

    @State private var emails: [Email] = []
    @State private var expanded: Set<String> = []
    @State private var error: String?
    /// The latest reload: an older one that answers later is dropped.
    @State private var reloads = 0

    private var role: String? { account.mailbox(id: mailboxId)?.role }
    private var latest: Email? { emails.last }

    var body: some View {
        ScrollView {
            // Lazy: a long conversation does not make a web view for every
            // open message at once, only as they scroll into view (#73).
            // Made ones stay, with their measured heights.
            LazyVStack(alignment: .leading, spacing: 0) {
                Text(email.subject?.isEmpty == false ? email.subject! : String(localized: "无主题"))
                    .font(.title2.bold())
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 12)
                    .textSelection(.enabled)

                if let error {
                    StatusCard(color: .red, title: String(localized: "没能打开这封邮件"), detail: error)
                        .padding(12)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .padding(.horizontal, 16)
                } else if emails.isEmpty {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.top, 40)
                }

                ForEach(emails) { message in
                    Divider().padding(.leading, 16)
                    MessageView(
                        account: account, email: message, isExpanded: expanded.contains(message.id),
                        toggle: {
                            withAnimation(Motion.standard) {
                                if expanded.contains(message.id) {
                                    expanded.remove(message.id)
                                } else {
                                    expanded.insert(message.id)
                                }
                            }
                        },
                        compose: compose
                    )
                }
            }
            .padding(.bottom, 24)
        }
        .navigationBarTitleDisplayMode(.inline)
        // Opened before the account connected (a cold launch from the
        // widget, the cached list): it waits, then loads once connected.
        .task(id: connection) {
            guard emails.isEmpty else { return }
            error = nil
            await load()
        }
        // A reply that arrived, or a change made elsewhere, while it is
        // open: read again, keeping what is folded and unfolded (#73).
        .onChange(of: account.mailChanges) {
            guard !emails.isEmpty else { return }
            reloads += 1
            let generation = reloads
            Task { await reload(generation) }
        }
        .toolbar { toolbar }
    }

    /// Drafts and deleted copies of a conversation stay out of the reader
    /// unless that is where it was opened.
    private func shown(_ thread: [Email]) -> [Email] {
        let trash = account.mailbox(role: .trash)?.id
        let visible = thread.filter { message in
            if message.isIn(mailboxId) { return true }
            if let trash, message.isIn(trash) { return false }
            return !message.isDraft
        }
        return visible.isEmpty ? thread : visible
    }

    /// The conversation again after a change on the server. New messages
    /// open (they are what changed); the rest stay as the user left them.
    /// Gone altogether: left as it is, the list takes the row away.
    private func reload(_ generation: Int) async {
        guard let thread = try? await account.thread(email.threadId), !thread.isEmpty,
            generation == reloads
        else { return }
        let next = shown(thread)
        guard next != emails else { return }
        let known = Set(emails.map(\.id))
        let arrived = next.filter { !known.contains($0.id) }
        withAnimation(Motion.standard) {
            emails = next
            expanded.formIntersection(next.map(\.id))
            expanded.formUnion(arrived.filter { !$0.isSeen }.map(\.id))
            if expanded.isEmpty, let last = next.last { expanded.insert(last.id) }
        }
        account.markRead(arrived)
    }

    private func load() async {
        do {
            let thread = try await account.thread(email.threadId)
            // Deleted meanwhile (opened from an old list or the widget):
            // said so, not a spinner for good (#73).
            guard !thread.isEmpty else {
                error = String(localized: "这封邮件已经不在了")
                return
            }
            emails = shown(thread)
            // The newest and the unread ones open; older read ones fold.
            expanded = Set(emails.filter { !$0.isSeen }.map(\.id))
            if let last = emails.last { expanded.insert(last.id) }
            account.markRead(emails)
        } catch {
            // Still connecting: keep waiting rather than fail.
            guard connection != .connecting else { return }
            self.error = error.localizedDescription
        }
    }

    private enum Connection { case connecting, failed, connected }

    private var connection: Connection {
        if account.service != nil { return .connected }
        return account.needsSignIn || account.connectionError != nil ? .failed : .connecting
    }

    /// Flagged when any of its emails is (an older one, say, that a
    /// "flagged" filter showed).
    private var isFlagged: Bool { emails.isEmpty ? email.isFlagged : emails.contains(where: \.isFlagged) }

    /// Flags the newest email, or takes the flag off every one; and shows
    /// it here too: this view keeps its own copy of the thread.
    private func toggleFlag() {
        // The newest here, not a reply that sits only in Sent.
        let target = emails.last { $0.isIn(mailboxId) } ?? latest ?? email
        let flagged = !isFlagged
        guard account.setFlagged(flagged, target) else { return }
        for index in emails.indices where flagged ? emails[index].id == target.id : true {
            emails[index].keywords[Keyword.flagged] = flagged ? true : nil
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .bottomBar) {
            if role != "archive" && role != "trash" {
                Button {
                    account.archive(email, from: mailboxId)
                    close()
                } label: {
                    Label("归档", systemImage: "archivebox")
                }
            }
            Button {
                account.trash(email, from: mailboxId)
                close()
            } label: {
                Label("删除", systemImage: "trash")
            }
            Menu {
                MoveMenu(account: account, current: mailboxId) { target in
                    account.move(email, from: mailboxId, to: target)
                    close()
                }
                if role == "junk" {
                    Button {
                        account.markNotJunk(email, from: mailboxId)
                        close()
                    } label: {
                        Label("不是垃圾邮件", systemImage: "tray.and.arrow.up")
                    }
                } else {
                    Button {
                        account.markJunk(email, from: mailboxId)
                        close()
                    } label: {
                        Label("标记为垃圾邮件", systemImage: "xmark.bin")
                    }
                }
                Button {
                    if account.setSeen(false, threadOf: email, in: mailboxId) { close() }
                } label: {
                    Label("标为未读", systemImage: "envelope.badge")
                }
                Button {
                    toggleFlag()
                } label: {
                    Label(isFlagged ? String(localized: "取消旗标") : String(localized: "加旗标"), systemImage: "flag")
                }
            } label: {
                Label("更多", systemImage: "ellipsis")
            }
            Spacer()
            if let latest {
                ReplyMenu(account: account, email: latest, compose: compose)
            }
            Button {
                compose(ComposeRequest(title: String(localized: "新邮件"), message: account.newMessage()))
            } label: {
                Label("写邮件", systemImage: "square.and.pencil")
            }
        }
    }
}

/// Reply, reply all and forward as one system menu.
struct ReplyMenu: View {
    let account: AccountModel
    let email: Email
    let compose: (ComposeRequest) -> Void

    var body: some View {
        Menu {
            Button {
                open(.reply, title: String(localized: "回复"))
            } label: {
                Label("回复", systemImage: "arrowshape.turn.up.left")
            }
            Button {
                open(.replyAll, title: String(localized: "全部回复"))
            } label: {
                Label("全部回复", systemImage: "arrowshape.turn.up.left.2")
            }
            Button {
                open(.forward, title: String(localized: "转发"))
            } label: {
                Label("转发", systemImage: "arrowshape.turn.up.right")
            }
        } label: {
            Label("回复", systemImage: "arrowshape.turn.up.left")
        } primaryAction: {
            open(.reply, title: String(localized: "回复"))
        }
    }

    /// Bodies over 1 MB are fetched whole first, so a forward is complete.
    private func open(_ kind: ReplyKind, title: String) {
        Task {
            do {
                let message = try await account.replyWithFullBody(kind, to: email)
                compose(ComposeRequest(title: title, message: message))
            } catch {
                account.show(error)
            }
        }
    }
}

/// One email of a thread: header, then the body when expanded.
private struct MessageView: View {
    let account: AccountModel
    let email: Email
    let isExpanded: Bool
    let toggle: () -> Void
    let compose: (ComposeRequest) -> Void

    @State private var showsRecipients = false
    @State private var allowsRemoteContent = false
    @State private var bodyHeight: CGFloat = 1
    @State private var previewURL: URL?
    @State private var loadingAttachment: String?
    @Environment(\.openURL) private var openURL

    /// Rendered once per email and setting: the body never changes, and
    /// the view is redrawn often (each height change of the web view).
    private var rendered: RenderedMessage {
        RenderCache.shared.rendered(email, account: account.config.id, allowRemoteContent: allowsRemoteContent)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if isExpanded {
                let content = rendered
                if content.hasRemoteContent && !allowsRemoteContent {
                    HStack(spacing: 12) {
                        StatusCard(color: .blue, title: String(localized: "已阻止远程图片"), detail: String(localized: "加载图片会让发件人知道你打开了邮件。"))
                        Button("加载图片") { allowsRemoteContent = true }
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.capsule)
                            .controlSize(.small)
                    }
                    .padding(12)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .padding(.horizontal, 16)
                    .padding(.bottom, 4)
                }
                MessageBodyView(
                    html: content.html,
                    blobs: content.blobs,
                    height: $bodyHeight,
                    loadBlob: { id, type, name in try await account.blob(id: id, name: name, type: type) },
                    open: open
                )
                .frame(height: bodyHeight)
                if !content.attachments.isEmpty {
                    attachments(content.attachments)
                }
            }
        }
        .quickLookPreview($previewURL)
    }

    /// The sender line folds the message; the recipients line under it is
    /// its own control, not inside that one (a tap there opened both).
    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Button(action: toggle) {
                Avatar(address: email.from?.first)
            }
            .buttonStyle(.plain)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Button(action: toggle) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(email.from?.first?.displayName ?? String(localized: "无发件人"))
                                .font(.body.weight(.semibold))
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text(MailDateFormatter.listString(for: email.receivedAt))
                                .font(.subheadline)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        if !isExpanded {
                            Text(email.preview ?? "")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(isExpanded ? String(localized: "轻点两下收起这封") : String(localized: "轻点两下展开这封"))
                if isExpanded {
                    recipientsLine
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var recipientsLine: some View {
        let to = email.to ?? []
        let cc = email.cc ?? []
        let me = account.myAddresses
        if showsRecipients {
            VStack(alignment: .leading, spacing: 2) {
                if !to.isEmpty { addressLine(String(localized: "收件人"), to) }
                if !cc.isEmpty { addressLine(String(localized: "抄送"), cc) }
                // The time it arrived, as the list and the header show: the
                // Date the sender wrote can be minutes or hours off (a draft
                // started earlier, a wrong clock).
                Text(MailDateFormatter.detailString(for: email.receivedAt))
                    .font(.footnote)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
            .onTapGesture { showsRecipients = false }
            .accessibilityElement(children: .combine)
            .accessibilityAction(named: "收起收件人") { showsRecipients = false }
        } else {
            let names = (to + cc).map { me.contains($0.email.lowercased()) ? String(localized: "我") : $0.displayName }
            let summary: String = {
                guard let first = names.first else { return String(localized: "无收件人") }
                return names.count == 1 ? String(localized: "发给 \(first)") : String(localized: "发给 \(first) 和另外 \(names.count - 1) 人")
            }()
            Button {
                showsRecipients = true
            } label: {
                Text(summary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("轻点两下显示全部收件人")
        }
    }

    private func addressLine(_ label: String, _ addresses: [EmailAddress]) -> some View {
        Text("\(label)：\(addresses.map(AddressFormatter.full).joined(separator: String(localized: "，")))")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
    }

    private func attachments(_ parts: [EmailBodyPart]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                if index > 0 { Divider().padding(.leading, 52) }
                Button {
                    Task { await preview(part) }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: part.symbol)
                            .font(.title3)
                            .foregroundStyle(.secondary)
                            .frame(width: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(part.name ?? String(localized: "附件")).font(.body).lineLimit(1)
                            Text(MailDateFormatter.byteCount(part.size))
                                .font(.footnote)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if loadingAttachment == part.blobId {
                            ProgressView()
                        }
                    }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 53)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        // Grey, not the grouped-list surface: the reader is white in light
        // mode, and a white block on it had no edge.
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }

    private func preview(_ part: EmailBodyPart) async {
        loadingAttachment = part.blobId
        defer { loadingAttachment = nil }
        do {
            previewURL = try await account.file(for: part)
        } catch {
            account.show(error)
        }
    }

    private func open(_ url: URL) {
        if url.scheme?.lowercased() == "mailto" {
            var message = account.newMessage()
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            message.to = AddressFormatter.parse(components?.path ?? "")
            message.subject = components?.queryItems?.first { $0.name.lowercased() == "subject" }?.value ?? ""
            message.body = components?.queryItems?.first { $0.name.lowercased() == "body" }?.value ?? ""
            compose(ComposeRequest(title: String(localized: "新邮件"), message: message))
        } else if Self.opensOutside(url) {
            openURL(url)
        } else {
            // shortcuts:, other apps' schemes: an email does not get to
            // start those with one tap.
            account.show(LinkRefused())
        }
    }

    /// Web pages, and phone numbers (the system asks before calling).
    static func opensOutside(_ url: URL) -> Bool {
        ["http", "https", "tel"].contains(url.scheme?.lowercased() ?? "")
    }
}

private struct LinkRefused: LocalizedError {
    var errorDescription: String? { String(localized: "这种链接不会从邮件里直接打开") }
}

/// Rendered bodies by account, email and remote-content setting (email ids
/// are only unique within an account). NSCache lets the system drop them
/// under memory pressure.
@MainActor
final class RenderCache {
    static let shared = RenderCache()
    private let cache = NSCache<NSString, Box>()

    private final class Box {
        let value: RenderedMessage
        init(_ value: RenderedMessage) { self.value = value }
    }

    init() { cache.countLimit = 50 }

    func rendered(_ email: Email, account: UUID, allowRemoteContent: Bool) -> RenderedMessage {
        // How much of the body is in hand too: a page rendered from the
        // preview or a cut-off body is not kept once the whole one comes.
        let values = email.bodyValues ?? [:]
        let body = "\(values.count)\(values.values.contains(where: \.isTruncated) ? "t" : "")"
        let key = "\(account.uuidString)|\(email.id)|\(body)|\(allowRemoteContent)" as NSString
        if let hit = cache.object(forKey: key) { return hit.value }
        let value = MessageRenderer.render(email, allowRemoteContent: allowRemoteContent)
        cache.setObject(Box(value), forKey: key)
        return value
    }

    /// Signed out: the pages and their parts' ids leave memory too.
    func removeAll() { cache.removeAllObjects() }
}
