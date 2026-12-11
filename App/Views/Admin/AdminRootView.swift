import JMAP
import KeelAdmin
import KeelCore
import SwiftUI

// The Stalwart admin, drawn from the schema the server serves at
// /api/schema (docs/ADMIN.md). Management and Settings are for
// administrators; Account is every user's own.

struct AdminRootView: View {
    let account: AccountModel
    let mail: MailService
    @State private var model: AdminModel?

    var body: some View {
        NavigationStack {
            Group {
                if let model {
                    AdminHomeView(model: model)
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("服务器")
            .navigationBarTitleDisplayMode(.inline)
        }
        .task {
            if model == nil { model = AdminModel(account: account, mail: mail) }
        }
    }
}

/// The three trees, each a group of rows.
private struct AdminHomeView: View {
    let model: AdminModel

    var body: some View {
        List {
            if let error = model.error {
                Section {
                    StatusCard(color: .orange, title: "打不开服务器管理", detail: error)
                        .listRowBackground(Color.orange.opacity(0.12))
                    Button("重试") { Task { await model.load() } }
                }
            }
            if let access = model.access {
                let layouts = access.navigation(native: AdminModel.native)
                if layouts.isEmpty {
                    ContentUnavailableView(
                        "没有可以管理的内容", systemImage: "lock",
                        description: Text("这个账号在服务器上没有管理权限。"))
                }
                ForEach(layouts, id: \.name) { layout in
                    Section {
                        ForEach(Array(layout.items.enumerated()), id: \.offset) { _, item in
                            AdminNavigationRow(model: model, item: item, showsIcon: true)
                        }
                    } header: {
                        Text(AdminText.navigation(layout.name))
                    } footer: {
                        if layout.name == "Settings" {
                            Text("监听端口、HTTP、TLS 证书、登录方式、数据存储、自动封禁这类改错就会连不上服务器的设置不在这里，要改请用 Stalwart 网页后台。")
                        }
                    }
                }
            }
        }
        .overlay {
            if model.access == nil && model.error == nil { ProgressView() }
        }
        .task {
            if model.access == nil { await model.load() }
        }
        .refreshable { await model.load() }
    }
}

/// A container's items: its links as rows, sub-containers as sections.
private struct AdminGroupView: View {
    let model: AdminModel
    let title: String
    let items: [LayoutItem]

    var body: some View {
        List {
            let links = items.filter(\.isLink)
            if !links.isEmpty {
                Section {
                    ForEach(Array(links.enumerated()), id: \.offset) { _, item in
                        AdminNavigationRow(model: model, item: item, showsIcon: false)
                    }
                }
            }
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                switch item {
                case .container(let name, _, let children):
                    Section(AdminText.navigation(name)) {
                        ForEach(Array(children.enumerated()), id: \.offset) { _, child in
                            AdminNavigationRow(model: model, item: child, showsIcon: false)
                        }
                    }
                case .link:
                    EmptyView()
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct AdminNavigationRow: View {
    let model: AdminModel
    let item: LayoutItem
    let showsIcon: Bool

    var body: some View {
        switch item {
        case .link(let name, let icon, let viewName):
            NavigationLink {
                AdminPageView(model: model, viewName: viewName, title: AdminText.navigation(name))
            } label: {
                label(name, icon)
            }
        case .container(let name, let icon, let items):
            NavigationLink {
                AdminGroupView(model: model, title: AdminText.navigation(name), items: items)
            } label: {
                label(name, icon)
            }
        }
    }

    @ViewBuilder
    private func label(_ name: String, _ icon: String?) -> some View {
        if showsIcon {
            Label(AdminText.navigation(name), systemImage: AdminIcon.symbol(icon))
        } else {
            Text(AdminText.navigation(name))
        }
    }
}

/// What a link opens.
struct AdminPageView: View {
    let model: AdminModel
    let viewName: String
    let title: String

    var body: some View {
        if viewName == "VacationResponse" {
            VacationView(account: model.account, service: model.mail)
        } else if viewName == "x:MailRule" {
            RulesView(account: model.account, service: model.mail)
        } else if viewName == "x:AppPassword" {
            AppPasswordsView(service: model.mail)
        } else if AdminAccess.webOnly.contains(viewName) {
            ContentUnavailableView(
                "这项设置请在网页后台改", systemImage: "network.slash",
                description: Text("改错了会连不上服务器，到时候手机上就改不回来了。"))
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
        } else if let access = model.access, let view = access.schema.resolve(viewName) {
            switch view.kind {
            case .singleton:
                AdminFormView(model: model, viewName: viewName, title: title, mode: .existing("singleton"))
            case .object where access.isCreateOnly(view):
                AdminCreateOnlyView(model: model, view: view, title: title)
            case .object:
                AdminListView(model: model, viewName: viewName, title: title)
            default:
                unsupported
            }
        } else {
            unsupported
        }
    }

    private var unsupported: some View {
        ContentUnavailableView(
            "Keel 还打不开这一页", systemImage: "hammer",
            description: Text("可以先在 Stalwart 的网页后台里操作。"))
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }
}

/// The schema names Lucide icons; these are their SF Symbol counterparts.
enum AdminIcon {
    static func symbol(_ name: String?) -> String {
        switch name {
        case "monitor": return "display"
        case "layout-dashboard": return "square.grid.2x2"
        case "users": return "person.2"
        case "globe": return "globe"
        case "send": return "paperplane"
        case "file-text": return "doc.text"
        case "activity": return "waveform.path.ecg"
        case "list-checks": return "checklist"
        case "boxes": return "shippingbox"
        case "zap": return "bolt"
        case "settings", "sliders-horizontal": return "gearshape"
        case "cable": return "cable.connector"
        case "database": return "cylinder.split.1x2"
        case "lock", "lock-keyhole": return "lock"
        case "unlock": return "lock.open"
        case "shield-check": return "checkmark.shield"
        case "shield-alert": return "exclamationmark.shield"
        case "mail": return "envelope"
        case "mail-minus": return "envelope.badge.shield.half.filled"
        case "inbox": return "tray"
        case "calendar": return "calendar"
        case "contact": return "person.crop.square"
        case "folder": return "folder"
        case "file-code": return "chevron.left.forwardslash.chevron.right"
        case "filter": return "line.3.horizontal.decrease"
        case "search", "search-code": return "magnifyingglass"
        case "chart-line": return "chart.xyaxis.line"
        case "clock": return "clock"
        case "brain": return "brain"
        case "app-window": return "macwindow"
        case "palette": return "paintpalette"
        case "route": return "arrow.triangle.branch"
        case "circle-user": return "person.crop.circle"
        case "key-round", "key-square": return "key"
        case "fingerprint": return "touchid"
        case "archive": return "archivebox"
        default: return "circle"
        }
    }
}
