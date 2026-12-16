import JMAP
import KeelAdmin
import SwiftUI

/// A domain's DNS records, as the server would have them (`dnsZoneFile`),
/// grouped by what they are for. A tap copies a record's value, ready for
/// the DNS host's form; the whole zone file can be shared.
struct DomainDNSView: View {
    /// The schema's view of the zone file, opened from a domain's menu.
    static let zoneView = "x:Domain/DomainZone"

    let model: AdminModel
    let id: String
    /// Shown until the domain's own name is read.
    let domain: String

    @State private var name: String?
    @State private var zone: String?
    @State private var error: String?
    @State private var copied: DNSRecord.ID?
    @State private var showing: DNSRecord?

    private var records: [DNSRecord] { zone.map(DNSZone.parse) ?? [] }
    private var domainName: String { name ?? domain }

    var body: some View {
        List {
            if let error {
                Section {
                    StatusCard(color: .red, title: String(localized: "没能读取"), detail: error)
                }
            }
            let groups = Dictionary(grouping: records, by: \.purpose).sorted { $0.key < $1.key }
            ForEach(Array(groups.enumerated()), id: \.element.key) { index, group in
                Section {
                    ForEach(group.value) { record in
                        row(record)
                    }
                } header: {
                    Text(Self.title(group.key))
                } footer: {
                    if index == groups.count - 1 {
                        Text("把这些记录加到域名的 DNS 服务商那里。服务器按现在的设置生成，改了 DKIM、证书等设置后会跟着变。")
                    }
                }
            }
        }
        .navigationTitle("DNS 记录")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let zone, !zone.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: zone, preview: SharePreview("\(domainName) 的 DNS 记录")) {
                        Label("分享", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
        .overlay {
            if zone == nil && error == nil {
                ProgressView()
            } else if zone != nil && records.isEmpty {
                EmptyState(title: String(localized: "没有 DNS 记录"), systemImage: "globe", detail: String(localized: "服务器没有给这个域名生成记录。"))
            }
        }
        .navigationDestination(item: $showing) { record in
            DNSRecordDetail(record: record, domain: domainName)
        }
        .task { if zone == nil { await load() } }
        .refreshable { await load() }
    }

    private func row(_ record: DNSRecord) -> some View {
        Button {
            copy(record.value, record: record)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(record.host(in: domainName))
                            .font(.body.monospaced())
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(record.type)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    Text(record.value)
                        .font(.footnote.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                Image(systemName: copied == record.id ? "checkmark" : "doc.on.doc")
                    .foregroundStyle(copied == record.id ? Color.green : Color.secondary)
                    .contentTransition(.symbolEffect(.replace))
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .accessibilityLabel("\(record.host(in: domainName))，\(record.type)，\(record.value)")
        .accessibilityHint("拷贝记录值")
        .contextMenu {
            Button("拷贝主机名", systemImage: "doc.on.doc") { copy(record.host(in: domainName), record: record) }
            Button("拷贝值", systemImage: "doc.on.doc") { copy(record.value, record: record) }
            Button("拷贝整行", systemImage: "text.alignleft") { copy(record.line, record: record) }
            Button("查看完整内容", systemImage: "text.magnifyingglass") { showing = record }
        }
    }

    private func copy(_ text: String, record: DNSRecord) {
        Clipboard.copy(text)
        Feedback.success()
        AccessibilityNotification.Announcement(String(localized: "已拷贝")).post()
        copied = record.id
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if copied == record.id { copied = nil }
        }
    }

    private func load() async {
        do {
            let found = try await model.service.get("x:Domain", ids: [id], properties: ["name", "dnsZoneFile"])
            guard let item = found.first else {
                error = String(localized: "这个域名已经不在了。")
                return
            }
            name = item["name"]?.stringValue
            zone = item["dnsZoneFile"]?.stringValue ?? ""
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    static func title(_ purpose: DNSRecord.Purpose) -> String {
        switch purpose {
        case .receiving: return String(localized: "收信")
        case .authentication: return String(localized: "发信认证（SPF、DKIM、DMARC）")
        case .security: return String(localized: "加密传输（MTA-STS、TLS 报告）")
        case .clients: return String(localized: "邮件 App 自动设置")
        case .other: return String(localized: "其他")
        }
    }
}

/// One record in full, to read and select: a long DKIM key does not fit
/// in a row.
private struct DNSRecordDetail: View {
    let record: DNSRecord
    let domain: String

    var body: some View {
        List {
            Section("主机名") {
                Text(record.host(in: domain)).font(.body.monospaced()).textSelection(.enabled)
            }
            Section("类型") {
                Text(record.type)
            }
            Section("值") {
                Text(record.value).font(.body.monospaced()).textSelection(.enabled)
            }
            Section("区域文件里的写法") {
                Text(record.line).font(.footnote.monospaced()).textSelection(.enabled)
            }
        }
        .navigationTitle(record.host(in: domain))
        .navigationBarTitleDisplayMode(.inline)
    }
}
