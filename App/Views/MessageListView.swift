import JMAP
import KeelCore
import SwiftUI

struct MessageListView: View {
    let account: AccountModel
    let mailboxId: String
    @Binding var selection: String?
    @Binding var opened: OpenedEmail?
    /// Set from outside (the quick action) to open the search field.
    @Binding var searchRequested: Bool
    /// Set from outside (the widget opening a message of this list's
    /// first page): a search or filter that would hide it goes. The
    /// message itself is opened from outside, so it opens with this list
    /// off screen too (iPhone).
    @Binding var revealRequest: String?
    let compose: (ComposeRequest) -> Void

    @Environment(NetworkMonitor.self) private var network
    @Environment(\.sheetZoom) private var sheetZoom

    @State private var query = ""
    /// The list's height, for the empty state row.
    @State private var listHeight: CGFloat = 0
    @State private var results: EmailPage?
    /// The text `results` are for, to fetch more of them.
    @State private var searchedText = ""
    @State private var isSearching = false
    @State private var isSearchingMore = false
    /// Bumped by every search and by clearing the field; answers to an
    /// older one are dropped.
    @State private var searchGeneration = 0
    /// The search field shows only once the search button is tapped, so it
    /// never pops in under the title on its own.
    @State private var showsSearch = false
    @State private var searchFocused = false

    @State private var filter: MailFilter = .all
    @State private var filtered: EmailPage?
    /// An open message that stopped matching `filter` while being read (e.g. an
    /// unread thread marked read on open), kept separate from `filtered` so
    /// server totals and pagination offsets stay exact.
    @State private var pinnedRow: Email?
    @State private var isFiltering = false
    /// While a filter's first page loads: what the mailbox already on the
    /// device has that matches, shown at once instead of a spinner.
    @State private var cachedMatches: [Email]?
    @State private var isFilteringMore = false
    @State private var filterGeneration = 0

    private var mailbox: Mailbox? { account.mailbox(id: mailboxId) }
    private var activeFilterPage: EmailPage? { filter == .all ? account.page(mailboxId) : filtered }
    private var page: EmailPage? { results ?? activeFilterPage }
    /// In Drafts, a server draft whose newer version is still on the
    /// device is not listed twice: the device copy stands for it.
    private var rows: [Email] {
        let list = allRows
        guard mailbox?.role == "drafts", results == nil else { return list }
        let replaced = Set(account.pendingDrafts.compactMap(\.replacing))
        return replaced.isEmpty ? list : list.filter { !replaced.contains($0.id) }
    }
    private var allRows: [Email] {
        if let results { return results.emails }
        guard filter != .all else { return account.page(mailboxId)?.emails ?? [] }
        var list = filtered?.emails ?? cachedMatches ?? []
        if let pinned = pinnedRow, !list.contains(where: { $0.id == pinned.id }) {
            if let sameThread = list.firstIndex(where: { $0.threadId == pinned.threadId }) {
                list[sameThread] = pinned
            } else {
                let index = list.firstIndex(where: { $0.receivedAt < pinned.receivedAt }) ?? list.endIndex
                list.insert(pinned, at: index)
            }
        }
        return list
    }
    private var hasMoreRows: Bool {
        if let results { return results.hasMore }
        guard filter != .all else { return account.page(mailboxId)?.hasMore == true }
        guard let filtered, let total = filtered.total else { return false }
        return filtered.position + filtered.emails.filter(filter.matches).count < total
    }
    private var isOutgoing: Bool { mailbox?.role == "sent" || mailbox?.role == "drafts" }
    private var showsFilters: Bool {
        results == nil && query.isEmpty && (filter != .all || !(account.page(mailboxId)?.emails.isEmpty ?? true))
    }
    /// Drafts that have not reached the server yet, on top of Drafts.
    private var pending: [PendingDraft] {
        guard mailbox?.role == "drafts", results == nil else { return [] }
        switch filter {
        case .all:
            return account.pendingDrafts.reversed()
        case .attachments:
            return account.pendingDrafts.reversed().filter { !$0.message.attachments.isEmpty }
        case .unread, .flagged:
            return []
        }
    }

    // Split up so the compiler can type-check each part in time.
    var body: some View {
        withListSync(withSearch(chrome))
    }

    private var chrome: some View {
        list
            .listStyle(.plain)
            .navigationTitle(mailbox.map(MailboxTree.title(for:)) ?? "")
            .toolbar { toolbarItems }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 0) {
                    if let undo = account.undo {
                        UndoBar(title: undo.title) { account.performUndo() }
                    }
                    if !network.isOnline {
                        OfflineBar()
                    }
                }
            }
            .animation(Motion.standard, value: account.undo?.id)
            .animation(Motion.standard, value: network.isOnline)
    }

    private func withSearch(_ content: some View) -> some View {
        content
            .modifier(SearchOnDemand(isOn: showsSearch, text: $query, isPresented: $searchFocused))
            .onChange(of: searchRequested, initial: true) {
                guard searchRequested else { return }
                searchRequested = false
                startSearch()
            }
            .onChange(of: revealRequest, initial: true) {
                guard revealRequest != nil else { return }
                revealRequest = nil
                clearSearchAndFilter()
            }
            .onChange(of: searchFocused) {
                // Cancelled: the field goes away again.
                if !searchFocused { showsSearch = false }
            }
            .onSubmit(of: .search) { Task { await search() } }
            .onChange(of: query) {
                guard query.isEmpty else { return }
                searchGeneration += 1
                results = nil
                isSearching = false
                if filter != .all {
                    Task { await loadFilter(keepSelection: true) }
                }
            }
            .refreshable {
                if results != nil {
                    await search()
                } else if filter != .all {
                    pinnedRow = nil
                    await account.pullToRefresh(mailboxId)
                    await loadFilter(keepSelection: false)
                } else {
                    await account.pullToRefresh(mailboxId)
                }
            }
    }

    private func withListSync(_ content: some View) -> some View {
        content
            .task {
                account.beginShowing(mailboxId)
                await account.refreshList(mailboxId)
            }
            .onDisappear { account.endShowing(mailboxId) }
            .onChange(of: account.page(mailboxId)) { oldPage, newPage in
                syncSnapshotsWithMailboxPage(from: oldPage, to: newPage)
            }
            .onChange(of: account.lastSync) {
                guard filter != .all, results == nil else { return }
                Task { await loadFilter(keepSelection: true) }
            }
            .onChange(of: account.pendingDestroyThreads) { before, after in
                // A delete from a search undone: the result comes back.
                if results != nil, !before.subtracting(after).isEmpty {
                    Task { await search() }
                    return
                }
                guard filter != .all, results == nil else { return }
                Task { await loadFilter(keepSelection: true) }
            }
            .onChange(of: selection) {
                if selection != pinnedRow?.id { pinnedRow = nil }
                guard let email = rows.first(where: { $0.id == selection }) else {
                    // Not one opened from outside that a search or filter
                    // here still leaves out (the widget's).
                    if opened?.email.id != selection { opened = nil }
                    return
                }
                opened = OpenedEmail(email: email, mailboxId: context(email))
                Feedback.selection()
            }
            .onChange(of: rows) {
                // The open email left this list (archived, deleted): close it.
                if let selection, !rows.contains(where: { $0.id == selection }), results == nil, !isSearching, !isFiltering,
                    opened?.fromOutside != true
                {
                    self.selection = nil
                }
            }
    }

    private var list: some View {
        List(selection: $selection) {
            if showsFilters {
                FilterBar(selected: filter) { picked in
                    pickFilter(picked)
                }
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .selectionDisabled()
            }
            if showsPlaceholders {
                ForEach(0..<6, id: \.self) { index in
                    PlaceholderRow(wide: index % 2 == 0)
                        .selectionDisabled()
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("正在加载")
                        .accessibilityHidden(index != 0)
                }
            }
            if !pending.isEmpty {
                Section("还没存到服务器") {
                    ForEach(pending) { draft in
                        Button {
                            Feedback.selection()
                            compose(
                                ComposeRequest(
                                    title: String(localized: "草稿"), message: draft.message, draftId: draft.replacing, pendingId: draft.id))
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
                    // In Trash, delete is for good: no full swipe from a
                    // search, where the row does not say it is in Trash.
                    .swipeActions(edge: .trailing, allowsFullSwipe: !(results != nil && deletesForever(email))) {
                        trailingActions(email)
                    }
                    .contextMenu { menu(email) }
                    .onAppear {
                        guard email.id == rows.last?.id else { return }
                        if results != nil {
                            Task { await searchMore() }
                        } else if filter != .all {
                            Task { await filterMore() }
                        } else {
                            Task { await account.loadMore(mailboxId) }
                        }
                    }
            }
            if hasMoreRows {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
                .listRowSeparator(.hidden)
            }
            // A row, not an overlay: an overlay sits in the safe area, which
            // grows and shrinks with the large title while pulling to
            // refresh, and the empty state jumped up and down with it (the
            // user). As a row it moves with the pull, like Mail.
            if showsEmptyState {
                emptyState
                    // 420 as tuned on a phone, less where the list is
                    // shorter (landscape, a split iPad), so it does not
                    // scroll on its own (#68). Larger text scrolls inside
                    // it (`inUpperThird`).
                    .frame(height: listHeight > 0 ? min(420, listHeight * 0.7) : 420)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .selectionDisabled()
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
    }

    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        if !showsSearch {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Feedback.selection()
                    startSearch()
                } label: {
                    Label("搜索", systemImage: "magnifyingglass")
                }
                .accessibilityIdentifier("search-button")
            }
        }
        ToolbarItemGroup(placement: .bottomBar) {
            Spacer()
            if !status.isEmpty {
                Text(status)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    // The bottom bar squeezed it to "更…". Kept from
                    // growing past what leaves the compose button room.
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                    .fixedSize()
                Spacer()
            }
        }
        .withoutSharedGlass()
        ToolbarItem(id: "compose", placement: .bottomBar) {
            Button {
                compose(ComposeRequest(
                    title: String(localized: "新邮件"), message: account.newMessage(), zoomSource: "compose"))
            } label: {
                Label("写邮件", systemImage: "square.and.pencil")
            }
        }
        .zoomSource("compose", in: sheetZoom)
    }

    /// Back to the whole mailbox, leaving the selection alone.
    private func clearSearchAndFilter() {
        if showsSearch || results != nil {
            searchGeneration += 1
            query = ""
            results = nil
            isSearching = false
            searchFocused = false
            showsSearch = false
        }
        if filter != .all {
            filterGeneration += 1
            pinnedRow = nil
            filter = .all
            filtered = nil
            cachedMatches = nil
            isFiltering = false
            isFilteringMore = false
        }
    }

    private func startSearch() {
        showsSearch = true
        // Once the field is there, focus it.
        Task { @MainActor in
            await Task.yield()
            searchFocused = true
        }
    }

    private var status: String {
        if isSearching { return String(localized: "正在搜索…") }
        if let results { return results.emails.isEmpty ? "" : String(localized: "找到 \(results.total ?? results.emails.count) 封") }
        if isFiltering && filtered == nil { return String(localized: "正在筛选…") }
        if filter != .all, let filtered {
            return filtered.emails.isEmpty ? "" : String(localized: "\(filter.title) \(filtered.total ?? filtered.emails.count) 封")
        }
        if account.isLoading(mailboxId) { return String(localized: "正在检查新邮件…") }
        // When `!network.isOnline`, `OfflineBar` already states the offline
        // status right above this bar, so don't repeat "离线" underneath it.
        if network.isOnline, account.connectionError != nil { return String(localized: "离线") }
        if let lastSync = account.lastSync {
            return String(localized: "更新于 \(MailDateFormatter.listString(for: lastSync))")
        }
        return ""
    }

    /// A filter's first page loading with nothing on the device matching:
    /// placeholder rows where the mail will be, not a spinner.
    private var showsPlaceholders: Bool {
        isFiltering && filtered == nil && results == nil && rows.isEmpty
    }

    /// Nothing to list, once something has loaded. Not while refreshing what
    /// is already shown (pull to refresh): it went away for the moment that
    /// loaded and came back, a flash.
    private var showsEmptyState: Bool {
        guard rows.isEmpty, pending.isEmpty, page != nil else { return false }
        if isFiltering, filtered == nil, results == nil { return false }
        return (!account.isLoading(mailboxId) || account.page(mailboxId) != nil)
            && (!isSearching || results != nil)
            && (!isFiltering || filtered != nil)
    }

    @ViewBuilder
    private var emptyState: some View {
        if results != nil {
            EmptyState(title: String(localized: "没有找到"), systemImage: "magnifyingglass", detail: String(localized: "换个关键词试试。"))
        } else {
            switch filter {
            case .unread:
                EmptyState(title: String(localized: "没有未读邮件"), systemImage: "envelope.open")
            case .flagged:
                EmptyState(title: String(localized: "没有加旗标的邮件"), systemImage: "flag")
            case .attachments:
                EmptyState(title: String(localized: "没有带附件的邮件"), systemImage: "paperclip")
            case .all:
                switch mailbox?.role {
                case "inbox": EmptyState(title: String(localized: "收件箱是空的"), systemImage: "tray", detail: String(localized: "新邮件会出现在这里。"))
                case "junk": EmptyState(title: String(localized: "没有垃圾邮件"), systemImage: "xmark.bin", detail: String(localized: "Stalwart 拦下的邮件会放在这里。"))
                case "trash": EmptyState(title: String(localized: "废纸篓是空的"), systemImage: "trash")
                default: EmptyState(title: String(localized: "这里没有邮件"), systemImage: "tray")
                }
            }
        }
    }

    // MARK: Filtering

    private func pickFilter(_ next: MailFilter) {
        guard next != filter else { return }
        filterGeneration += 1
        selection = nil
        opened = nil
        pinnedRow = nil
        filter = next
        filtered = nil
        cachedMatches = next == .all ? nil : account.page(mailboxId)?.emails.filter(next.matches)
        isFilteringMore = false
        guard next != .all else {
            isFiltering = false
            return
        }
        Task { await loadFilter(keepSelection: false) }
    }

    private func loadFilter(keepSelection: Bool) async {
        let active = filter
        guard active != .all else { return }
        filterGeneration += 1
        let generation = filterGeneration
        if filtered == nil { isFiltering = true }
        defer { if generation == filterGeneration { isFiltering = false } }
        let limit = max(50, min(filtered?.emails.count ?? 0, 200))
        do {
            let found = try await account.filteredEmails(in: mailboxId, filter: active, limit: limit)
            guard generation == filterGeneration, filter == active else { return }
            // Keep the open message pinned separately while it is being read so
            // marking an unread thread read on open does not close the reader
            // or distort `filtered`'s pagination count and offset.
            if keepSelection,
                let selectedId = selection,
                !found.emails.contains(where: { $0.id == selectedId }),
                let openRow = filtered?.emails.first(where: { $0.id == selectedId })
                    ?? (pinnedRow?.id == selectedId ? pinnedRow : nil),
                !isPendingDeleteHere(openRow.threadId)
            {
                let mainPage = account.page(mailboxId)
                let stillInMailbox: Bool
                if found.emails.contains(where: { $0.threadId == openRow.threadId }) {
                    stillInMailbox = true
                } else if found.queryState == nil {
                    // Offline filtering can only verify threads in the cached mailbox page.
                    stillInMailbox = mainPage?.emails.contains(where: { $0.threadId == openRow.threadId }) == true
                } else {
                    stillInMailbox = try await account.containsThread(openRow.threadId, in: mailboxId)
                }
                guard generation == filterGeneration, filter == active else { return }
                if stillInMailbox, selection == selectedId, !isPendingDeleteHere(openRow.threadId) {
                    var kept = openRow
                    if let updated = mainPage?.emails.first(where: { $0.id == kept.id }) {
                        kept.keywords = updated.keywords
                    }
                    pinnedRow = kept
                } else {
                    pinnedRow = nil
                }
            } else {
                pinnedRow = nil
            }
            filtered = found
            cachedMatches = nil
        } catch {
            guard generation == filterGeneration else { return }
            account.show(error)
        }
    }

    private func filterMore() async {
        guard filter != .all, let current = filtered, hasMoreRows, !isFilteringMore else { return }
        let active = filter
        let generation = filterGeneration
        isFilteringMore = true
        // Another filter meanwhile has its own load under way: not ended
        // by this older one finishing (#73).
        defer { if generation == filterGeneration { isFilteringMore = false } }
        let offset = current.position + current.emails.filter(active.matches).count
        do {
            let next = try await account.filteredEmails(in: mailboxId, filter: active, position: offset)
            guard generation == filterGeneration, filter == active, var merged = filtered else { return }
            let knownThreads = Set(merged.emails.map(\.threadId))
            let added = next.emails.filter { !knownThreads.contains($0.threadId) }
            merged.emails += added
            merged.threadCounts.merge(next.threadCounts) { _, new in new }
            merged.total = added.isEmpty ? offset : next.total
            filtered = merged
        } catch {
            account.show(error)
        }
    }

    /// Mirrors local flag/read/move updates performed through `AccountModel`
    /// (for instance inside `ThreadView`) onto `filtered` and `results`.
    private func syncSnapshotsWithMailboxPage(from oldPage: EmailPage?, to newPage: EmailPage?) {
        guard let newPage else { return }
        let byId = Dictionary(newPage.emails.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let byThread = Dictionary(newPage.emails.map { ($0.threadId, $0) }, uniquingKeysWith: { a, _ in a })
        let oldByThread = Dictionary((oldPage?.emails ?? []).map { ($0.threadId, $0) }, uniquingKeysWith: { a, _ in a })
        // Only an optimistic local `removeRow` shrinks the page without a new
        // server `queryState`; a server refresh updates `lastSync` and reloads.
        let removedThreads: Set<String>
        if let oldPage, newPage.queryState == oldPage.queryState, newPage.emails.count < oldPage.emails.count {
            let newThreads = Set(newPage.emails.map(\.threadId))
            removedThreads = Set(oldPage.emails.map(\.threadId)).subtracting(newThreads)
        } else {
            removedThreads = []
        }

        func syncKeywords(_ item: inout Email) {
            if let exact = byId[item.id] {
                item.keywords = exact.keywords
            } else if let sibling = byThread[item.threadId],
                let before = oldByThread[item.threadId],
                before.isSeen != sibling.isSeen
            {
                item.keywords[Keyword.seen] = sibling.isSeen ? true : nil
            }
        }

        if var current = filtered {
            if !removedThreads.isEmpty {
                let before = current.emails.count
                current.emails.removeAll { removedThreads.contains($0.threadId) }
                let dropped = before - current.emails.count
                if dropped > 0 { current.total = current.total.map { max(0, $0 - dropped) } }
            }
            for index in current.emails.indices {
                syncKeywords(&current.emails[index])
            }
            filtered = current
        }

        if var pinned = pinnedRow {
            if removedThreads.contains(pinned.threadId) {
                pinnedRow = nil
            } else {
                syncKeywords(&pinned)
                pinnedRow = pinned
            }
        }

        if var current = results {
            // Archived or deleted from the reader opened from a result: the
            // row goes, as it does from the list (#73).
            if !removedThreads.isEmpty {
                let before = current.emails.count
                current.emails.removeAll { removedThreads.contains($0.threadId) }
                let dropped = before - current.emails.count
                if dropped > 0 { current.total = current.total.map { max(0, $0 - dropped) } }
            }
            for index in current.emails.indices {
                syncKeywords(&current.emails[index])
            }
            results = current
        }
    }

    // MARK: Search

    private func search() async {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        searchGeneration += 1
        let generation = searchGeneration
        isSearching = true
        isSearchingMore = false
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
        defer { if generation == searchGeneration { isSearchingMore = false } }
        do {
            let next = try await account.search(searchedText, position: current.position + current.emails.count)
            // Cleared, or a new search replaced these meanwhile. Merged into
            // the results as they are now: a flag set meanwhile stays.
            guard generation == searchGeneration, var merged = results else { return }
            let knownThreads = Set(merged.emails.map(\.threadId))
            let added = next.emails.filter { !knownThreads.contains($0.threadId) }
            merged.emails += added
            merged.threadCounts.merge(next.threadCounts) { _, new in new }
            // Nothing new: the end, not another round at the bottom (#73).
            merged.total = added.isEmpty ? merged.position + merged.emails.count : next.total
            results = merged
        } catch {
            account.show(error)
        }
    }

    /// Where an action on this row applies: the list's mailbox, or for a
    /// search result a mailbox the email is in, Sent and Drafts last: an
    /// archive there would take the user's own copies out of Sent.
    private func context(_ email: Email) -> String {
        if results == nil || email.isIn(mailboxId) { return mailboxId }
        return account.home(of: email) ?? mailboxId
    }

    /// Drafts open in the composer, everything else in the reader.
    @ViewBuilder
    private func row(_ email: Email) -> some View {
        let count = page?.threadCounts[email.threadId]
            ?? account.page(mailboxId)?.threadCounts[email.threadId]
            ?? 1
        let content = MessageRow(
            email: email, threadCount: count,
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
                    title: String(localized: "草稿"), message: account.resume(full), draftId: full.hasTruncatedBody ? nil : full.id))
        } catch {
            account.show(error)
        }
    }

    /// Search and filter results are this view's own copies, so changes go
    /// there too.
    private func updateSnapshots(threadId: String, _ change: (inout Email) -> Void) {
        if var current = results {
            for index in current.emails.indices where current.emails[index].threadId == threadId {
                change(&current.emails[index])
            }
            results = current
        }
        if var current = filtered {
            for index in current.emails.indices where current.emails[index].threadId == threadId {
                change(&current.emails[index])
            }
            filtered = current
        }
        if var pinned = pinnedRow, pinned.threadId == threadId {
            change(&pinned)
            pinnedRow = pinned
        }
    }

    private func setSeen(_ seen: Bool, _ email: Email) {
        guard account.setSeen(seen, threadOf: email, in: context(email)) else { return }
        // Unread marks this one email only, as the account does.
        updateSnapshots(threadId: email.threadId) {
            if seen || $0.id == email.id { $0.keywords[Keyword.seen] = seen ? true : nil }
        }
    }

    private func setFlagged(_ flagged: Bool, _ email: Email) {
        guard account.setFlagged(flagged, email) else { return }
        updateSnapshots(threadId: email.threadId) { $0.keywords[Keyword.flagged] = flagged ? true : nil }
    }

    /// Search and filtered pages are this view's own copies: the thread leaves
    /// them now, and the query runs again once the server has the change.
    private func afterAction(_ email: Email, _ action: Task<Void, Never>?) {
        // Offline moves return nil without scheduling a Trash delete.
        guard action != nil || account.pendingDestroyThreads.contains(email.threadId) else { return }
        if var current = results {
            current.emails.removeAll { $0.threadId == email.threadId }
            results = current
            guard let action else { return }
            Task {
                await action.value
                await search()
            }
            return
        }
        if filter != .all, var current = filtered {
            if pinnedRow?.threadId == email.threadId { pinnedRow = nil }
            let before = current.emails.count
            current.emails.removeAll { $0.threadId == email.threadId }
            let dropped = before - current.emails.count
            if dropped > 0 { current.total = current.total.map { max(0, $0 - dropped) } }
            filtered = current
            guard let action else { return }
            Task {
                await action.value
                await loadFilter(keepSelection: true)
            }
        }
    }

    @ViewBuilder
    private func leadingActions(_ email: Email) -> some View {
        Button {
            setSeen(!email.isSeen, email)
        } label: {
            Label(email.isSeen ? String(localized: "未读") : String(localized: "已读"), systemImage: email.isSeen ? "envelope.badge" : "envelope.open")
        }
        .tint(.blue)
        Button {
            setFlagged(!email.isFlagged, email)
        } label: {
            Label(email.isFlagged ? String(localized: "取消旗标") : String(localized: "旗标"), systemImage: email.isFlagged ? "flag.slash" : "flag")
        }
        .tint(.orange)
    }

    /// Waiting to be deleted for good: only ever from Trash. The same
    /// thread elsewhere (a copy in the inbox) stays.
    private func isPendingDeleteHere(_ threadId: String) -> Bool {
        mailbox?.role == "trash" && account.pendingDestroyThreads.contains(threadId)
    }

    private func deletesForever(_ email: Email) -> Bool {
        account.mailbox(id: context(email))?.role == "trash"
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
            Label(results != nil && role == "trash" ? String(localized: "永久删除") : String(localized: "删除"), systemImage: "trash")
        }
    }

    @ViewBuilder
    private func menu(_ email: Email) -> some View {
        let source = context(email)
        let role = account.mailbox(id: source)?.role
        Button {
            setSeen(!email.isSeen, email)
        } label: {
            Label(email.isSeen ? String(localized: "标为未读") : String(localized: "标为已读"), systemImage: email.isSeen ? "envelope.badge" : "envelope.open")
        }
        Button {
            setFlagged(!email.isFlagged, email)
        } label: {
            Label(email.isFlagged ? String(localized: "取消旗标") : String(localized: "加旗标"), systemImage: "flag")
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

/// The shape of a message row, greyed out, while a filter's mail loads.
private struct PlaceholderRow: View {
    let wide: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Color.clear.frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("发件人名字")
                    Spacer(minLength: 8)
                    Text("12:00").font(.subheadline)
                }
                Text(wide ? String(localized: "邮件的主题写在这里一行") : String(localized: "邮件的主题")).font(.subheadline)
                Text(wide ? String(localized: "邮件开头的几句话，大概两行长短，占住摘要的位置，看着像一封信") : String(localized: "邮件开头的几句话"))
                    .font(.subheadline)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 4)
        .redacted(reason: .placeholder)
    }
}

extension MailFilter {
    /// Each filter its own colour (the user asked), the selected chip
    /// filled with it: the flag orange as in Mail, unread blue like the
    /// unread dot.
    var color: Color {
        switch self {
        case .all: .teal
        case .unread: .blue
        case .flagged: .orange
        case .attachments: .purple
        }
    }
}

/// Edge-to-edge horizontal filter capsules at the top of a mailbox list.
/// Every chip is its own glass. The selected one is filled with its
/// filter's colour, and picking another slides that fill over (the user's
/// reference recording): a capsule the size of the selected chip moves
/// along the row, and each chip shows its own colour, white label on top,
/// where the capsule covers it. Mid-slide the old chip's colour leaves on
/// one side as the new one's comes in on the other, the labels split
/// where its edge is.
private struct FilterBar: View {
    let selected: MailFilter
    let pick: (MailFilter) -> Void
    /// The chip shown as picked. Follows `selected` under its own
    /// animation, so the fill slides over and the list doesn't animate
    /// along. Starts as `selected`: starting empty, the first pick showed
    /// at once and the fill jumped instead of sliding (seen frame by frame
    /// on the simulator).
    @State private var shown: MailFilter
    /// Where each chip is in the row, for the fill to slide to.
    @State private var frames: [MailFilter: CGRect] = [:]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let row = "filter-row"
    /// Measured off the reference recording frame by frame: quick off the
    /// mark, about 90% of the way in 150ms, settled by 270ms, no
    /// overshoot. A critically damped spring of 0.25s matches it; the
    /// softer one before slowed into the chip and wobbled there (the user).
    private static let slide = Animation.spring(response: 0.25, dampingFraction: 1)

    init(selected: MailFilter, pick: @escaping (MailFilter) -> Void) {
        self.selected = selected
        self.pick = pick
        _shown = State(initialValue: selected)
    }

    var body: some View {
        let current = shown
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                GlassGroup {
                    HStack(spacing: 8) {
                        ForEach(MailFilter.allCases, id: \.self) { item in
                            chip(item, current: current)
                                .id(item)
                        }
                    }
                    .coordinateSpace(.named(Self.row))
                }
            }
            .contentMargins(.horizontal, 16, for: .scrollContent)
            // Glass casts a soft shadow; clipped to the strip it showed as a
            // grey band behind the chips.
            .scrollClipDisabled()
            .onChange(of: selected) { _, picked in
                withAnimation(reduceMotion ? Motion.standard : Self.slide) {
                    shown = picked
                    // The picked chip scrolls into view, as in the reference.
                    proxy.scrollTo(picked, anchor: .center)
                }
            }
        }
    }

    private func chip(_ item: MailFilter, current: MailFilter) -> some View {
        let isSelected = current == item
        let choose: () -> Void = {
            // The selected chip stays selected: pressed, it only swells.
            guard !isSelected else { return }
            Feedback.selection()
            pick(item)
        }
        return label(item, onColour: false)
            .overlay {
                ZStack {
                    Capsule().fill(item.color)
                    label(item, onColour: true)
                }
                .modifier(SlideFill(item: item, current: current, frames: frames, reduceMotion: reduceMotion))
            }
            // Every chip, the selected one too, swells under a finger.
            .chipGlass()
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.row)) } action: { frame in
                frames[item] = frame
            }
            .padding(.vertical, 5)
            .contentShape(Rectangle())
            // A tap, not a Button: in the list row a Button picked the filter
            // while a finger still held it (the user). A tap only counts when
            // the finger lifts; the glass still swells under it.
            .onTapGesture(perform: choose)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(item.title)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { choose() }
            .accessibilityIdentifier("filter-\(item.rawValue)")
    }

    /// One layout for both layers, so the white label sits exactly on the
    /// plain one. One weight selected or not: a bolder one widened the chip.
    private func label(_ item: MailFilter, onColour: Bool) -> some View {
        HStack(spacing: 5) {
            if let symbol = item.symbol {
                Image(systemName: symbol)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(onColour ? Color.white : item.color)
            }
            Text(item.title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(onColour ? Color.white : .primary)
        }
        // The glass container proposes less than the label needs, which
        // cut “未读” down to “…”.
        .fixedSize()
        .padding(.horizontal, 14)
        .frame(minHeight: 34)
    }
}

/// Shows a chip's colour layer where the sliding capsule covers it. The
/// capsule is the selected chip's frame, so animating `current` moves it,
/// and every chip cuts the same moving shape out of its own colour.
/// Reduce Motion: nothing moves, the colour fades in and out.
private struct SlideFill: ViewModifier {
    let item: MailFilter
    let current: MailFilter
    let frames: [MailFilter: CGRect]
    let reduceMotion: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceMotion {
            content.opacity(item == current ? 1 : 0)
        } else {
            content.mask(alignment: .topLeading) {
                if let mine = frames[item], let fill = frames[current] {
                    Capsule()
                        .frame(width: fill.width, height: fill.height)
                        .offset(x: fill.minX - mine.minX, y: fill.minY - mine.minY)
                }
            }
        }
    }
}

/// The search field under the title, there only while searching.
private struct SearchOnDemand: ViewModifier {
    let isOn: Bool
    @Binding var text: String
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        if isOn {
            content.searchable(
                text: $text, isPresented: $isPresented, placement: .navigationBarDrawer(displayMode: .always),
                prompt: String(localized: "搜索全部邮件"))
        } else {
            content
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
                Text(names.isEmpty ? String(localized: "无收件人") : String(localized: "发给 \(names.joined(separator: String(localized: "、")))"))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(MailDateFormatter.listString(for: draft.savedAt))
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Text(draft.message.subject.isEmpty ? String(localized: "无主题") : draft.message.subject)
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
            return names.isEmpty ? String(localized: "无收件人") : String(localized: "发给 \(names.joined(separator: String(localized: "、")))")
        }
        return email.from?.first?.displayName ?? String(localized: "无发件人")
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
                Text(email.subject?.isEmpty == false ? email.subject! : String(localized: "无主题"))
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
            [email.isSeen ? nil : String(localized: "未读"), email.isFlagged ? String(localized: "旗标") : nil, email.hasAttachment ? String(localized: "有附件") : nil]
                .compactMap { $0 }.joined(separator: String(localized: "，")))
    }
}
