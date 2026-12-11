import JMAP
import KeelCore
import SwiftUI

/// How long a new masked address lasts. Lasting ones are for sites kept for
/// years; temporary ones for a code or a one-off sign-up.
enum MaskedLifetime: String, CaseIterable, Identifiable {
    case forever, hour, day, week, month

    var id: String { rawValue }

    var title: String {
        switch self {
        case .forever: "不过期"
        case .hour: "1 小时"
        case .day: "1 天"
        case .week: "7 天"
        case .month: "30 天"
        }
    }

    func expiry(from now: Date = Date()) -> Date? {
        switch self {
        case .forever: nil
        case .hour: now.addingTimeInterval(3600)
        case .day: now.addingTimeInterval(86_400)
        case .week: now.addingTimeInterval(7 * 86_400)
        case .month: now.addingTimeInterval(30 * 86_400)
        }
    }
}

enum MaskedText {
    /// "还剩 5 小时", or the day it ends when that is more than a week away.
    static func remaining(until date: Date, now: Date = Date()) -> String {
        let seconds = date.timeIntervalSince(now)
        if seconds <= 0 { return "已过期" }
        if seconds < 3600 { return "还剩 \(max(1, Int(seconds / 60))) 分钟" }
        if seconds < 86_400 { return "还剩 \(Int(seconds / 3600)) 小时" }
        if seconds < 7 * 86_400 { return "还剩 \(Int(seconds / 86_400)) 天" }
        return deadline(date) + "到期"
    }

    /// "12月12日 20:30".
    static func deadline(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter.string(from: date)
    }

    static func message(for error: Error) -> String {
        if case MailError.rejected(let rejection) = error, rejection.type == "overQuota" {
            return "隐藏地址已经到上限了，删掉不用的再建。"
        }
        return error.localizedDescription
    }
}

/// Addresses that deliver here without showing the real one: lasting ones
/// for sites, temporary ones that stop working after a while.
struct MaskedEmailsView: View {
    let service: MailService
    @State private var addresses: [MaskedEmail]?
    @State private var error: String?
    @State private var creating: MaskedLifetime?
    @State private var deleting: MaskedEmail?
    @State private var copiedId: String?
    /// Addresses whose switch is on its way to the server: one at a time,
    /// so a quick on-off-on can't land out of order.
    @State private var switching: Set<String> = []
    /// Moves on by itself so a temporary address leaves its section and
    /// counts down while the screen stays open.
    @State private var now = Date()

    var body: some View {
        let all = addresses ?? []
        let temporary = all.filter { $0.isTemporary && !$0.isExpired(at: now) }
        let lasting = all.filter { !$0.isTemporary }
        let expired = all.filter { $0.isExpired(at: now) }
        List {
            if let error {
                Section {
                    StatusCard(color: .red, title: "出错了", detail: error)
                        .listRowBackground(Color.red.opacity(0.12))
                }
            }
            if !temporary.isEmpty {
                Section("临时地址") {
                    ForEach(temporary) { row($0, now: now) }
                }
            }
            if !lasting.isEmpty {
                Section("长期地址") {
                    ForEach(lasting) { row($0, now: now) }
                }
            }
            if !expired.isEmpty {
                Section {
                    ForEach(expired) { row($0, now: now) }
                } header: {
                    Text("已过期")
                } footer: {
                    Text("过期的地址不再收信，可以删掉。")
                }
            }
            if !all.isEmpty {
                Section {
                } footer: {
                    Text("发到这些地址的邮件都进你的收件箱，对方看不到你的真实地址。轻点拷贝地址；不想再收就停用或删除。")
                }
            }
        }
        .navigationTitle("隐藏邮件地址")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        creating = .forever
                    } label: {
                        Label("长期地址", systemImage: "envelope.badge.shield.half.filled")
                    }
                    Button {
                        creating = .day
                    } label: {
                        Label("临时地址", systemImage: "timer")
                    }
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
                    title: "还没有隐藏地址", systemImage: "envelope.badge.shield.half.filled",
                    detail: "注册网站时用它代替真实地址，不想收了就停用。点右上角的 + 新建。")
            }
        }
        .confirmationDialog(
            "删除后，发到这个地址的邮件会被退回。", isPresented: Binding { deleting != nil } set: { if !$0 { deleting = nil } },
            titleVisibility: .visible, presenting: deleting
        ) { address in
            Button("删除 \(address.email)", role: .destructive) { delete(address) }
        }
        .sheet(item: $creating, onDismiss: { Task { await load() } }) { lifetime in
            NewMaskedEmailView(service: service, lifetime: lifetime)
        }
        .task { await load() }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                now = Date()
            }
        }
        .refreshable { await load() }
    }

    private func row(_ address: MaskedEmail, now: Date) -> some View {
        let works = address.enable && !address.isExpired(at: now)
        return Button {
            copy(address)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(address.email)
                    .foregroundStyle(works ? Color.primary : Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(detail(address, now: now))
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
            if !address.isExpired(at: now) {
                Button(address.enable ? "停用" : "启用") { setEnabled(!address.enable, address) }
                    .tint(address.enable ? .orange : .green)
                    .disabled(switching.contains(address.id))
            }
        }
        .contextMenu {
            Button {
                copy(address)
            } label: {
                Label("拷贝地址", systemImage: "doc.on.doc")
            }
            if !address.isExpired(at: now) {
                Button {
                    setEnabled(!address.enable, address)
                } label: {
                    Label(address.enable ? "停用" : "启用", systemImage: address.enable ? "pause.circle" : "play.circle")
                }
                .disabled(switching.contains(address.id))
            }
            Button(role: .destructive) {
                deleting = address
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private func detail(_ address: MaskedEmail, now: Date) -> String {
        if copiedId == address.id { return "已拷贝" }
        var parts = [address.description?.isEmpty == false ? address.description! : "未写用途"]
        if address.isExpired(at: now) {
            parts.append("已过期")
        } else if !address.enable {
            parts.append("已停用")
        } else if let expiresAt = address.expiresAt {
            parts.append(MaskedText.remaining(until: expiresAt, now: now))
        }
        return parts.joined(separator: " · ")
    }

    private func load() async {
        now = Date()
        do {
            addresses = try await service.maskedEmails()
            error = nil
        } catch {
            self.error = MaskedText.message(for: error)
        }
    }

    private func copy(_ address: MaskedEmail) {
        UIPasteboard.general.string = address.email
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
                await load()
                self.error = MaskedText.message(for: error)
            }
        }
    }

    private func delete(_ address: MaskedEmail) {
        addresses?.removeAll { $0.id == address.id }
        Task {
            do {
                try await service.destroyMaskedEmail(address.id)
                Feedback.success()
            } catch {
                // It is back in the list: say why it still works.
                await load()
                self.error = MaskedText.message(for: error)
            }
        }
    }
}

/// What a new address is for and how long it lasts, then the address,
/// already copied.
private struct NewMaskedEmailView: View {
    let service: MailService
    @State var lifetime: MaskedLifetime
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
                        if let expiresAt = made.expiresAt {
                            Text("\(MaskedText.deadline(expiresAt)) 自动失效，之后发到这里的邮件会被退回。")
                        } else {
                            Text("发到这里的邮件都进你的收件箱。不想再收就在列表里停用或删除。")
                        }
                    }
                } else {
                    Section {
                        TextField("用途", text: $purpose, prompt: Text("比如：淘宝、某个论坛"))
                            .focused($focused)
                            .submitLabel(.done)
                            .onSubmit { Task { await create() } }
                        Picker("有效期", selection: $lifetime) {
                            ForEach(MaskedLifetime.allCases) { option in
                                Text(option.title).tag(option)
                            }
                        }
                        .pickerStyle(.menu)
                    } footer: {
                        Text(
                            lifetime == .forever
                                ? "长期有效，适合注册要一直用的网站。用途只有你自己看得到。"
                                : "到期自动失效，适合收一次验证码。用途只有你自己看得到。")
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
            .navigationTitle(lifetime == .forever ? "新建长期地址" : "新建临时地址")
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
            let address = try await service.createMaskedEmail(description: purpose, expiresAt: lifetime.expiry())
            made = address
            error = nil
            copy(address)
        } catch {
            Feedback.warning()
            self.error = MaskedText.message(for: error)
        }
    }

    private func copy(_ address: MaskedEmail) {
        UIPasteboard.general.string = address.email
        copied = true
        Feedback.success()
    }
}
