import JMAP
import KeelAdmin
import KeelCore
import SwiftUI

/// 服务器管理 as an administrator uses it: the things they come to do,
/// grouped; a few words under a name only where the name alone is unclear
/// (the user found a line under every row too much). Everything else Stalwart
/// has, under its own names, is behind 全部设置 at the bottom.
struct ServerHomeView: View {
    let model: AdminModel
    @State private var counts: [String: Int] = [:]

    struct Entry {
        let view: String
        let title: String
        let detail: String
        let symbol: String
        let color: Color
        /// Its count shows at the end of the row.
        var counted = false
    }

    struct EntryGroup {
        let title: String
        let entries: [Entry]
    }

    static let groups: [EntryGroup] = [
        EntryGroup(title: String(localized: "概况"), entries: [
            Entry(
                view: AdminAccess.dashboard, title: String(localized: "仪表盘"), detail: String(localized: "收发量、拦截和性能"),
                symbol: "chart.bar.xaxis", color: .blue),
        ]),
        EntryGroup(title: String(localized: "用户和域名"), entries: [
            Entry(
                view: "x:Account/User", title: String(localized: "用户"), detail: "",
                symbol: "person.2.fill", color: .blue, counted: true),
            Entry(
                view: "x:Account/Group", title: String(localized: "群组"), detail: String(localized: "多人共用一个地址"),
                symbol: "person.3.fill", color: .indigo, counted: true),
            Entry(
                view: "x:MailingList", title: String(localized: "邮件列表"), detail: String(localized: "转发给一组人"),
                symbol: "list.bullet", color: .teal, counted: true),
            Entry(
                view: "x:Domain", title: String(localized: "域名"), detail: "",
                symbol: "globe", color: .green, counted: true),
        ]),
        EntryGroup(title: String(localized: "收发情况"), entries: [
            Entry(
                view: "x:QueuedMessage", title: String(localized: "待发送"), detail: "",
                symbol: "tray.and.arrow.up.fill", color: .orange, counted: true),
            Entry(
                view: "x:Trace/OutboundDelivery", title: String(localized: "发信记录"), detail: String(localized: "送达与失败原因"),
                symbol: "paperplane.fill", color: .blue),
            Entry(
                view: "x:Trace/InboundDelivery", title: String(localized: "收信记录"), detail: String(localized: "收下与拒收原因"),
                symbol: "tray.and.arrow.down.fill", color: .green),
        ]),
        EntryGroup(title: String(localized: "垃圾邮件和安全"), entries: [
            Entry(
                view: "x:SpamSettings", title: String(localized: "垃圾邮件过滤"), detail: "",
                symbol: "xmark.bin.fill", color: .red),
            Entry(
                view: "x:MemoryLookupKey/SpamBlockedDomain", title: String(localized: "拒收的域名"), detail: "",
                symbol: "hand.raised.fill", color: .red),
            Entry(
                view: "x:MemoryLookupKey/SpamTrustedDomain", title: String(localized: "信任的域名"), detail: "",
                symbol: "checkmark.seal.fill", color: .green),
            Entry(
                view: "x:BlockedIp", title: String(localized: "封禁的 IP"), detail: "",
                symbol: "nosign", color: .gray, counted: true),
            Entry(
                view: "x:AllowedIp", title: String(localized: "放行的 IP"), detail: "",
                symbol: "checkmark.shield.fill", color: .gray),
        ]),
        EntryGroup(title: String(localized: "排查问题"), entries: [
            Entry(
                view: "x:Log", title: String(localized: "运行日志"), detail: "",
                symbol: "doc.text.fill", color: .gray),
            Entry(
                view: "x:Task/TaskFailed", title: String(localized: "失败的后台任务"), detail: "",
                symbol: "exclamationmark.triangle.fill", color: .orange, counted: true),
            Entry(
                view: "x:DmarcExternalReport", title: String(localized: "域名认证报告"), detail: String(localized: "各家邮箱的检查结果"),
                symbol: "checkmark.shield", color: .blue),
            Entry(
                view: AdminAccess.deliveryTest, title: String(localized: "投递测试"), detail: String(localized: "能不能发到某个域名"),
                symbol: "paperplane.circle.fill", color: .teal),
            Entry(
                view: AdminAccess.liveTracing, title: String(localized: "实时追踪"), detail: String(localized: "服务器此刻在做的事"),
                symbol: "waveform.path.ecg", color: .indigo),
        ]),
    ]

    /// The groups with only what this account may open.
    static func visible(_ access: AdminAccess) -> [(group: EntryGroup, entries: [Entry])] {
        groups.compactMap { group in
            let entries = group.entries.filter { access.isVisible($0.view, native: AdminModel.native) }
            return entries.isEmpty ? nil : (group, entries)
        }
    }

    var body: some View {
        List {
            if let error = model.error {
                Section {
                    StatusCard(color: .red, title: String(localized: "打不开服务器管理"), detail: error)
                    Button("重试") { Task { await model.load() } }
                }
            }
            if let access = model.access {
                let groups = Self.visible(access)
                if groups.isEmpty {
                    ContentUnavailableView(
                        "这个账号不是管理员", systemImage: "lock",
                        description: Text("服务器上的用户、域名和收发记录只有管理员能看。"))
                }
                Section {
                    StatusCard(
                        color: .green, title: model.account.config.baseURL.host() ?? String(localized: "服务器"),
                        detail: model.account.config.serverImplementation ?? "Stalwart")
                }
                ForEach(groups, id: \.group.title) { item in
                    Section(item.group.title) {
                        ForEach(item.entries, id: \.view) { entry in
                            NavigationLink {
                                AdminPageView(model: model, viewName: entry.view, title: entry.title)
                            } label: {
                                ServerEntryRow(
                                    title: entry.title, detail: entry.detail, symbol: entry.symbol,
                                    color: entry.color, count: counts[entry.view])
                            }
                        }
                    }
                }
                Section {
                    NavigationLink {
                        AdminAllSettingsView(model: model)
                    } label: {
                        ServerEntryRow(
                            title: String(localized: "全部设置"), detail: "",
                            symbol: "gearshape.2.fill", color: .gray, count: nil)
                    }
                } footer: {
                    Text("端口、证书等设置请在网页后台修改。")
                }
            }
        }
        .navigationTitle("服务器管理")
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if model.access == nil && model.error == nil { ProgressView() }
        }
        .task {
            if model.access == nil { await model.load() }
            await loadCounts()
        }
        .refreshable {
            await model.load()
            await loadCounts()
        }
    }

    private func loadCounts() async {
        guard let access = model.access else { return }
        let counted = Self.visible(access).flatMap(\.entries).filter(\.counted).map(\.view)
        await withTaskGroup(of: (String, Int?).self) { group in
            for view in counted {
                group.addTask { (view, await model.count(view)) }
            }
            for await (view, count) in group {
                // Not read (the page left, the network dropped): the count
                // shown stays, not wiped (#73).
                if let count { counts[view] = count }
            }
        }
    }
}

/// A row of 服务器管理: a coloured icon, what it is, a few words on what it
/// is for (when it needs them), and how many there are.
struct ServerEntryRow: View {
    let title: String
    let detail: String
    let symbol: String
    let color: Color
    let count: Int?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(color, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if !detail.isEmpty {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if let count {
                Text("\(count)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
