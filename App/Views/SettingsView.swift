import JMAP
import KeelCore
import SwiftUI

struct SettingsView: View {
    let account: AccountModel
    @Environment(AppModel.self) private var app
    @AppStorage(Feedback.key) private var haptics = true
    @State private var confirmsSignOut = false

    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        return short
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if account.needsSignIn {
                        StatusCard(color: .red, title: "登录已失效", detail: "请退出后重新登录。")
                            .listRowBackground(Color.red.opacity(0.12))
                    } else if let error = account.connectionError {
                        StatusCard(color: .orange, title: "连不上服务器", detail: error)
                            .listRowBackground(Color.orange.opacity(0.12))
                    } else {
                        StatusCard(
                            color: .green, title: "已连接",
                            detail: [account.config.serverImplementation, account.config.baseURL.host()]
                                .compactMap { $0 }.joined(separator: " · ")
                        )
                        .listRowBackground(Color.green.opacity(0.12))
                    }
                }

                Section("账号") {
                    LabeledContent("邮箱", value: account.config.email)
                    if account.config.username != account.config.email {
                        LabeledContent("用户名", value: account.config.username)
                    }
                    LabeledContent("登录方式", value: authDescription)
                    if account.identities.count > 1 {
                        LabeledContent("发件地址", value: "\(account.identities.count) 个")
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
                    Toggle("触感反馈", isOn: $haptics)
                }

                Section {
                    Button("退出登录", role: .destructive) { confirmsSignOut = true }
                        .frame(maxWidth: .infinity)
                } footer: {
                    Text("Keel \(version)")
                        .frame(maxWidth: .infinity)
                        .padding(.top, 8)
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .confirmationDialog(signOutWarning, isPresented: $confirmsSignOut, titleVisibility: .visible) {
                Button("退出登录", role: .destructive) { app.signOut() }
            }
        }
    }

    private var signOutWarning: String {
        let pending = account.pendingDrafts.count
        guard pending > 0 else { return "退出登录后，这台设备上的缓存会被清除。" }
        return "还有 \(pending) 封草稿只存在这台设备上，退出登录会把它们一起删掉。"
    }

    private var authDescription: String {
        switch account.config.auth {
        case .password: return "应用密码"
        case .oauth: return "Stalwart 登录页"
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
                Text(quota.name ?? (isOctets ? "邮件" : "数量"))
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
