import JMAP
import KeelCore
import SwiftUI

/// The accounts, and what applies to the whole app.
struct SettingsView: View {
    /// The account on screen.
    let account: AccountModel
    @Environment(AppModel.self) private var app
    @AppStorage(Feedback.key) private var haptics = true
    @State private var addingAccount = false
    /// The on-screen account's server admin, when it may have one.
    @State private var server: AdminModel?
    @State private var grantingManagement = false

    /// What the 服务器 section shows.
    private enum ServerEntry { case home, accountSettings, failed }

    /// Shown as soon as the settings open when it was known to administer
    /// the server, not a moment later. Not an administrator: the pages the
    /// account may still open there (its password, two-step sign-in, app
    /// passwords). Not loaded: why, and a retry, not nothing.
    private var serverEntry: ServerEntry? {
        guard let server else { return nil }
        guard let access = server.access else {
            if account.administersServer == true { return .home }
            return server.error == nil ? nil : .failed
        }
        if server.administers { return .home }
        return access.navigation(native: AdminModel.native).isEmpty ? nil : .accountSettings
    }

    private var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("账号") {
                    ForEach(app.accounts, id: \.config.id) { item in
                        NavigationLink {
                            AccountSettingsView(account: item, isOnScreen: item === account)
                        } label: {
                            AccountRow(account: item, isOnScreen: item === account)
                        }
                    }
                }

                if let server, let entry = serverEntry {
                    Section("服务器") {
                        switch entry {
                        case .home:
                            NavigationLink {
                                ServerHomeView(model: server)
                            } label: {
                                ServerEntryRow(
                                    title: String(localized: "服务器管理"), detail: "",
                                    symbol: "server.rack", color: .blue, count: nil)
                            }
                        case .accountSettings:
                            // Usually only its own account's pages; a
                            // narrower administrator's other pages with them.
                            let accountOnly = server.access?.navigation(native: AdminModel.native)
                                .allSatisfy { $0.name == "Account" } ?? true
                            let title = accountOnly ? String(localized: "账号安全") : String(localized: "服务器设置")
                            NavigationLink {
                                AdminAllSettingsView(model: server, title: title)
                            } label: {
                                ServerEntryRow(
                                    title: title,
                                    detail: accountOnly ? String(localized: "密码和两步验证") : "",
                                    symbol: "lock.shield", color: .blue, count: nil)
                            }
                        case .failed:
                            Button {
                                Task { await load(server) }
                            } label: {
                                ServerEntryRow(
                                    title: String(localized: "服务器管理"), detail: String(localized: "读取失败，点一下重试"),
                                    symbol: "server.rack", color: .red, count: nil)
                            }
                            .foregroundStyle(Color.primary)
                        }
                    }
                } else if account.needsManagementGrant {
                    Section("服务器") {
                        Button {
                            grantingManagement = true
                        } label: {
                            ServerEntryRow(
                                title: String(localized: "服务器管理"), detail: String(localized: "需要再授权一次"),
                                symbol: "server.rack", color: .blue, count: nil)
                        }
                        .foregroundStyle(Color.primary)
                    }
                }

                Section {
                    Toggle("触感反馈", isOn: $haptics)
                } footer: {
                    Text("Keel \(version)")
                        .frame(maxWidth: .infinity)
                        .padding(.top, 8)
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        addingAccount = true
                    } label: {
                        Label("添加账号", systemImage: "plus")
                    }
                }
            }
            .sheet(isPresented: $addingAccount) {
                SignInView(adding: true)
            }
            .sheet(isPresented: $grantingManagement) {
                SignInView(existing: account.config, grantingManagement: true)
            }
        }
        .task(id: account.service != nil && account.features.management) {
            guard let service = account.service, account.features.management else {
                server = nil
                return
            }
            let model = AdminModel(account: account, mail: service)
            server = model
            await load(model)
        }
    }

    private func load(_ model: AdminModel) async {
        await model.load()
        if model.access != nil { account.administersServer = model.administers }
    }
}

/// An account in the list: its address, and how it is doing if it is the
/// one on screen (the others are not connected).
private struct AccountRow: View {
    let account: AccountModel
    let isOnScreen: Bool

    private var status: (String, Color)? {
        guard isOnScreen else { return nil }
        if account.needsSignIn { return (String(localized: "登录已失效"), .red) }
        if account.connectionError != nil { return (String(localized: "连不上服务器"), .red) }
        // Just opened: not connected yet, and not a problem either.
        if account.service == nil { return (String(localized: "正在连接服务器…"), .blue) }
        return (String(localized: "已连接"), .green)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(account.config.email)
            HStack(spacing: 6) {
                if let status {
                    Circle().fill(status.1).frame(width: 8, height: 8)
                    Text(status.0).foregroundStyle(status.1)
                    Text("·").foregroundStyle(.secondary)
                }
                Text(account.config.baseURL.host() ?? "").foregroundStyle(.secondary)
            }
            .font(.footnote)
        }
        .accessibilityElement(children: .combine)
    }
}

/// One account: how it is connected, its storage, signing out.
struct AccountSettingsView: View {
    let account: AccountModel
    let isOnScreen: Bool
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var confirmsSignOut = false
    @State private var reauthenticating = false
    @State private var grantingManagement = false
    @State private var vacationOn: Bool?
    /// Counts each time this page shows, so the reply's state is read again
    /// on the way back from its page (#73).
    @State private var appearances = 0

    var body: some View {
        Form {
            if isOnScreen {
                Section {
                    if account.needsSignIn {
                        StatusCard(color: .red, title: String(localized: "登录已失效"), detail: String(localized: "密码改了或授权被撤销，请重新登录。"))
                        Button("重新登录") { reauthenticating = true }
                    } else if let error = account.connectionError {
                        StatusCard(color: .red, title: String(localized: "连不上服务器"), detail: error)
                    } else if account.service == nil {
                        StatusCard(
                            color: .blue, title: String(localized: "正在连接服务器…"),
                            detail: account.config.baseURL.host())
                    } else {
                        StatusCard(
                            color: .green, title: String(localized: "已连接"),
                            detail: [account.config.serverImplementation, account.config.baseURL.host()]
                                .compactMap { $0 }.joined(separator: " · ")
                        )
                    }
                }
            }

            Section {
                if account.config.username != account.config.email {
                    LabeledContent("用户名", value: account.config.username)
                }
                LabeledContent("服务器", value: account.config.baseURL.host() ?? "")
                LabeledContent("登录方式", value: authDescription)
                if account.identities.count > 1 {
                    LabeledContent("发件地址", value: String(localized: "\(account.identities.count) 个"))
                }
            }

            if let service = account.service, account.features != .none || account.needsManagementGrant {
                Section {
                    if account.features.vacation {
                        NavigationLink {
                            VacationView(account: account, service: service)
                        } label: {
                            if account.unsavedVacation != nil {
                                LabeledContent("自动回复") {
                                    Text("修改没存上").foregroundStyle(.red)
                                }
                            } else {
                                LabeledContent("自动回复", value: vacationOn.map { $0 ? String(localized: "开启") : String(localized: "关闭") } ?? "")
                            }
                        }
                    }
                    if account.features.management {
                        NavigationLink("收信规则") { RulesView(account: account, service: service) }
                        NavigationLink("应用密码") { AppPasswordsView(service: service) }
                    } else if account.needsManagementGrant {
                        Button("再授权一次，开启收信规则、应用密码和临时邮箱") { grantingManagement = true }
                    }
                } header: {
                    Text("服务器")
                } footer: {
                    Text("存在服务器上，换设备也生效。")
                }
            }

            if !account.quotas.isEmpty {
                Section("存储空间") {
                    ForEach(account.quotas) { quota in
                        QuotaRow(quota: quota)
                    }
                }
            }

            Section {
                Button("退出登录", role: .destructive) { confirmsSignOut = true }
                    .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(account.config.email)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(signOutWarning, isPresented: $confirmsSignOut, titleVisibility: .visible) {
            Button("退出登录", role: .destructive) {
                app.signOut(account)
                dismiss()
            }
        }
        .sheet(isPresented: $reauthenticating) {
            SignInView(existing: account.config)
        }
        .sheet(isPresented: $grantingManagement) {
            SignInView(existing: account.config, grantingManagement: true)
        }
        // Features come from the cache before connecting: look again once
        // the connection is up, not only when they change.
        .onAppear { appearances += 1 }
        .task(id: "\(account.features.vacation && account.service != nil)-\(appearances)") {
            // Again on the way back from the automatic reply.
            guard account.features.vacation, let service = account.service else { return }
            // A change still on its way from that page lands first.
            await account.vacationWrite?.value
            vacationOn = try? await service.vacationResponse().isEnabled
        }
    }

    private var signOutWarning: String {
        let pending = account.pendingDrafts.count
        guard pending > 0 else { return String(localized: "退出后，这个账号在这台设备上的缓存会被清除。") }
        return String(localized: "还有 \(pending) 封草稿只存在这台设备上，退出登录会把它们一起删掉。")
    }

    private var authDescription: String {
        switch account.config.auth {
        case .password: return String(localized: "应用密码")
        case .oauth: return String(localized: "Stalwart 登录页")
        }
    }
}

private struct QuotaRow: View {
    let quota: Quota

    private var fraction: Double {
        guard quota.hardLimit > 0 else { return 0 }
        return min(Double(quota.used) / Double(quota.hardLimit), 1)
    }

    private var isOctets: Bool { quota.resourceType == "octets" }

    private func format(_ value: Int) -> String {
        isOctets ? MailDateFormatter.byteCount(value) : "\(value)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(quota.name ?? (isOctets ? String(localized: "邮件") : String(localized: "数量")))
                Spacer()
                Text("\(format(quota.used)) / \(format(quota.hardLimit))")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: fraction)
                .tint(fraction > 0.9 ? Color.red : Color.accentColor)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}
