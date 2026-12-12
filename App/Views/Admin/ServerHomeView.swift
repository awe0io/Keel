import JMAP
import KeelAdmin
import KeelCore
import SwiftUI

/// 服务器管理 as an administrator uses it: the things they come to do,
/// grouped, each with a line saying what it is for. Everything else Stalwart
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
        EntryGroup(title: "用户和域名", entries: [
            Entry(
                view: "x:Account/User", title: "用户", detail: "能在这台服务器上收发邮件的人",
                symbol: "person.2.fill", color: .blue, counted: true),
            Entry(
                view: "x:Account/Group", title: "群组", detail: "几个人共用一个地址，比如 team@",
                symbol: "person.3.fill", color: .indigo, counted: true),
            Entry(
                view: "x:MailingList", title: "邮件列表", detail: "发到这个地址的信转给一组人，外部地址也行",
                symbol: "list.bullet", color: .teal, counted: true),
            Entry(
                view: "x:Domain", title: "域名", detail: "收哪些域名的邮件，要加的 DNS 记录也在这里",
                symbol: "globe", color: .green, counted: true),
        ]),
        EntryGroup(title: "收发情况", entries: [
            Entry(
                view: "x:QueuedMessage", title: "待发送", detail: "还在排队或正在重试的邮件",
                symbol: "tray.and.arrow.up.fill", color: .orange, counted: true),
            Entry(
                view: "x:Trace/OutboundDelivery", title: "发信记录", detail: "发出去的信送到没有，没送到是什么原因",
                symbol: "paperplane.fill", color: .blue),
            Entry(
                view: "x:Trace/InboundDelivery", title: "收信记录", detail: "别人发来的信收下没有，拒收是什么原因",
                symbol: "tray.and.arrow.down.fill", color: .green),
        ]),
        EntryGroup(title: "垃圾邮件和安全", entries: [
            Entry(
                view: "x:SpamSettings", title: "垃圾邮件过滤", detail: "开不开过滤，可疑到什么程度算垃圾",
                symbol: "xmark.bin.fill", color: .red),
            Entry(
                view: "x:MemoryLookupKey/SpamBlockedDomain", title: "拒收的域名", detail: "这些域名发来的信都当垃圾邮件",
                symbol: "hand.raised.fill", color: .red),
            Entry(
                view: "x:MemoryLookupKey/SpamTrustedDomain", title: "信任的域名", detail: "这些域名发来的信不做垃圾判定",
                symbol: "checkmark.seal.fill", color: .green),
            Entry(
                view: "x:BlockedIp", title: "封禁的 IP", detail: "被封掉的连接来源，误封的在这里解封",
                symbol: "nosign", color: .gray, counted: true),
            Entry(
                view: "x:AllowedIp", title: "放行的 IP", detail: "永远不会被封的地址，比如自己家的网络",
                symbol: "checkmark.shield.fill", color: .gray),
        ]),
        EntryGroup(title: "排查问题", entries: [
            Entry(
                view: "x:Log", title: "运行日志", detail: "服务器最近做了什么、报了什么错",
                symbol: "doc.text.fill", color: .gray),
            Entry(
                view: "x:Task/TaskFailed", title: "没做成的后台任务", detail: "建索引、清理这类后台工作失败的记录",
                symbol: "exclamationmark.triangle.fill", color: .orange, counted: true),
            Entry(
                view: "x:DmarcExternalReport", title: "别家发来的认证报告", detail: "Gmail 这类服务商检查你的域名发信的结果",
                symbol: "checkmark.shield", color: .blue),
        ]),
    ]

    /// The groups with only what this account may open.
    static func visible(_ access: AdminAccess) -> [(group: EntryGroup, entries: [Entry])] {
        groups.compactMap { group in
            let entries = group.entries.filter { access.isVisible($0.view) }
            return entries.isEmpty ? nil : (group, entries)
        }
    }

    var body: some View {
        List {
            if let error = model.error {
                Section {
                    StatusCard(color: .red, title: "打不开服务器管理", detail: error)
                        .listRowBackground(Color.red.opacity(0.12))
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
                        color: .green, title: model.account.config.baseURL.host() ?? "服务器",
                        detail: model.account.config.serverImplementation ?? "Stalwart")
                        .listRowBackground(Color.green.opacity(0.12))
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
                            title: "全部设置", detail: "Stalwart 的所有选项，按服务器上的名字列出",
                            symbol: "gearshape.2.fill", color: .gray, count: nil)
                    }
                } footer: {
                    Text("端口、证书、登录方式、数据存储这类改错就会连不上服务器的设置，只能在 Stalwart 网页后台改。")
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
                counts[view] = count
            }
        }
    }
}

/// A row of 服务器管理: a coloured icon, what it is, a line on what it is
/// for, and how many there are.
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
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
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
