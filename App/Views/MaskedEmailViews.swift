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

// MARK: - Lasting addresses

/// Addresses that deliver here without showing the real one, kept for the
/// sites they were given to.
struct MaskedEmailsView: View {
    let account: AccountModel

    var body: some View {
        NavigationStack {
            ManagementGate(account: account, feature: "隐藏地址", systemImage: "eye.slash") { service in
                MaskedAddressList(service: service, account: account)
            }
            .navigationTitle("隐藏地址")
        }
    }
}

private struct MaskedAddressList: View {
    let service: MailService
    let account: AccountModel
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
            NewMaskedEmailView(service: service, account: account)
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
            let all = try await service.maskedEmails()
            account.noteHiddenAddresses(all)
            addresses = all.filter { !TempMail.isOurs($0) && !deleted.contains($0.id) }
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
    let account: AccountModel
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
            account.noteHiddenAddresses([address])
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
