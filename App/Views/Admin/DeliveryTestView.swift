import JMAP
import KeelAdmin
import SwiftUI

/// Stalwart's delivery test: the server looks up a domain's mail servers
/// and talks to them as if sending (for an address, up to asking whether
/// it takes that recipient), and each step shows here as it happens.
struct DeliveryTestView: View {
    let model: AdminModel

    enum Status: Equatable {
        case idle, running, finished, stopped
        /// Cut off before the server said it was done.
        case interrupted(String)
        /// The server would not run it.
        case refused(title: String, detail: String?)
    }

    @AppStorage("deliveryTestTarget") private var target = ""
    @State private var tested = ""
    @State private var report = DeliveryReport()
    @State private var status = Status.idle
    @State private var task: Task<Void, Never>?
    @State private var startedAt = Date()
    @FocusState private var editing: Bool
    @Environment(\.scenePhase) private var scenePhase

    private var isRunning: Bool { status == .running }
    private var testsAddress: Bool { tested.contains("@") }
    private var canStart: Bool { DeliveryReport.isTarget(target) }

    var body: some View {
        List {
            Section {
                TextField("域名或邮件地址", text: $target)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .focused($editing)
                    .onSubmit { if canStart && !isRunning { start() } }
                    .disabled(isRunning)
            } footer: {
                Text("服务器会去连对方的收信服务器，看邮件能不能送到。填邮件地址时还会问对方收不收这个地址，不会真的发信。")
            }
            Section {
                Button {
                    isRunning ? stop() : start()
                } label: {
                    Text(isRunning ? String(localized: "停止") : String(localized: "开始测试")).submitLabel()
                }
                .prominentGlassButton()
                .disabled(!isRunning && !canStart)
                .frame(maxWidth: .infinity)
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
            if status != .idle {
                Section {
                    summary
                }
            }
            ForEach(report.groups.filter { !$0.steps.isEmpty }) { group in
                Section(group.hostname.map { String(localized: "投递到 \($0)") } ?? String(localized: "查找")) {
                    ForEach(group.steps) { step in
                        DeliveryStepRow(step: step)
                    }
                }
            }
        }
        .navigationTitle("投递测试")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if status == .finished {
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: reportText, preview: SharePreview("投递测试：\(tested)")) {
                        Label("分享结果", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
        .onDisappear { task?.cancel() }
        .onChange(of: scenePhase) { _, phase in
            // The connection does not outlive the app going away.
            if phase == .background && isRunning {
                task?.cancel()
                report.halt()
                status = .interrupted(String(localized: "Keel 切到了后台，测试停了。回来后可以再测一次。"))
            }
        }
    }

    @ViewBuilder
    private var summary: some View {
        switch status {
        case .idle:
            EmptyView()
        case .running:
            HStack(spacing: 12) {
                ProgressView()
                VStack(alignment: .leading, spacing: 2) {
                    Text("正在测试 \(tested)").font(.subheadline.weight(.semibold)).foregroundStyle(.blue)
                    Text(report.current.map { DeliveryStepRow.title($0.kind) } ?? String(localized: "正在连接服务器…"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)
        case .finished:
            if let host = report.deliveredTo(address: testsAddress) {
                StatusCard(
                    color: .green, title: testsAddress ? String(localized: "对方收这个地址") : String(localized: "可以投递"),
                    detail: String(localized: "经由 \(host)"))
            } else if let step = report.failure(address: testsAddress) {
                StatusCard(
                    color: .red, title: step.kind == "rcptTo" ? String(localized: "对方不收这个地址") : String(localized: "投递不了"),
                    detail: [DeliveryStepRow.title(step.kind), step.detail].compactMap { $0 }.joined(separator: String(localized: "："))
                )
            } else {
                StatusCard(color: .red, title: String(localized: "投递不了"), detail: String(localized: "没有一台收信服务器走完全程。"))
            }
        case .stopped:
            StatusCard(color: .blue, title: String(localized: "已停止"), detail: String(localized: "上面是停止前做完的步骤。"))
        case .interrupted(let why):
            StatusCard(color: .red, title: String(localized: "测试中断"), detail: why)
        case .refused(let title, let detail):
            StatusCard(color: .red, title: title, detail: detail)
        }
    }

    private func start() {
        editing = false
        task?.cancel()
        tested = target.trimmingCharacters(in: .whitespaces)
        report = DeliveryReport()
        status = .running
        startedAt = Date()
        Feedback.selection()
        task = Task {
            do {
                let stages = try await model.service.deliveryTest(to: tested)
                for try await stage in stages {
                    report.add(stage)
                }
                guard !Task.isCancelled else { return }
                if report.finished {
                    status = .finished
                    let delivered = report.deliveredTo(address: testsAddress) != nil
                    if delivered { Feedback.success() } else { Feedback.warning() }
                    AccessibilityNotification.Announcement(delivered ? String(localized: "测试完成，可以投递") : String(localized: "测试完成，投递不了")).post()
                } else {
                    report.halt()
                    status = .interrupted(String(localized: "服务器没说完就断开了，可以再测一次。"))
                }
            } catch {
                guard !Task.isCancelled else { return }
                report.halt()
                status = Self.status(for: error)
            }
        }
    }

    private func stop() {
        task?.cancel()
        task = nil
        report.halt()
        status = .stopped
    }

    static func status(for error: Error) -> Status {
        switch error {
        case JMAPError.http(403, _), JMAPError.unauthorized:
            return .refused(title: String(localized: "这个账号不能做投递测试"), detail: String(localized: "要有“投递测试”权限。"))
        case JMAPError.http(404, _):
            return .refused(title: String(localized: "服务器没有开放投递测试"), detail: String(localized: "可能是版本太旧，或者反向代理没放行 /api/live/。"))
        case JMAPError.http(400, let problem):
            return .refused(title: String(localized: "服务器不接受这个目标"), detail: problem?.detail)
        default:
            return .interrupted(error.localizedDescription)
        }
    }

    /// The result as text, to send to whoever runs the other server.
    private var reportText: String {
        var lines = [String(localized: "投递测试：\(tested)"), startedAt.formatted(date: .abbreviated, time: .standard)]
        if let host = report.deliveredTo(address: testsAddress) {
            lines.append(String(localized: "结果：可以投递，经由 \(host)"))
        } else if let step = report.failure(address: testsAddress) {
            lines.append(String(localized: "结果：投递不了（\(DeliveryStepRow.title(step.kind))：\(step.detail ?? "")）"))
        }
        for group in report.groups where !group.steps.isEmpty {
            lines.append("")
            lines.append(group.hostname.map { String(localized: "投递到 \($0)") } ?? String(localized: "查找"))
            for step in group.steps {
                var line = "\(DeliveryStepRow.mark(step.state)) \(DeliveryStepRow.title(step.kind))"
                if let elapsed = step.elapsed { line += String(localized: "（\(DeliveryStepRow.duration(elapsed))）") }
                if let detail = step.detail, !detail.isEmpty {
                    line += String(localized: "：") + detail.replacingOccurrences(of: "\n", with: String(localized: "，"))
                }
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n")
    }
}

/// One step: how it went, what it is, what came of it, how long it took.
struct DeliveryStepRow: View {
    let step: DeliveryReport.Step

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            icon
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.title(step.kind))
                if let detail = Self.detail(step), !detail.isEmpty {
                    Text(detail)
                        .font(.footnote.monospaced())
                        .foregroundStyle(step.state == .failed ? Color.red : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 8)
            if let elapsed = step.elapsed {
                Text(Self.duration(elapsed))
                    .font(.footnote)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .layoutPriority(1)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(Self.stateName(step.state))
    }

    @ViewBuilder
    private var icon: some View {
        switch step.state {
        case .running:
            ProgressView().controlSize(.mini)
        case .succeeded:
            Circle().fill(Color.green).frame(width: 8, height: 8)
        case .failed:
            Circle().fill(Color.red).frame(width: 8, height: 8)
        case .absent, .stopped:
            Circle().fill(Color.secondary.opacity(0.5)).frame(width: 8, height: 8)
        }
    }

    static func title(_ kind: String) -> String {
        switch kind {
        case "mxLookup": return String(localized: "查找收信服务器（MX）")
        case "mtaStsFetch": return String(localized: "读取加密策略（MTA-STS）")
        case "tlsRptLookup": return String(localized: "查找加密报告地址（TLS-RPT）")
        case "mtaStsVerify": return String(localized: "符合加密策略（MTA-STS）")
        case "ipLookup": return String(localized: "解析 IP 地址")
        case "tlsaLookup": return String(localized: "查找证书记录（DANE）")
        case "connection": return String(localized: "连接 25 端口")
        case "readGreeting": return String(localized: "等对方问候")
        case "ehlo": return String(localized: "打招呼（EHLO）")
        case "startTls": return String(localized: "加密连接（STARTTLS）")
        case "daneVerify": return String(localized: "校验证书（DANE）")
        case "mailFrom": return String(localized: "发件人检查（MAIL FROM）")
        case "rcptTo": return String(localized: "收件人检查（RCPT TO）")
        case "quit": return String(localized: "断开连接")
        default: return kind
        }
    }

    static func detail(_ step: DeliveryReport.Step) -> String? {
        switch (step.kind, step.state) {
        case ("mtaStsFetch", .succeeded):
            switch step.detail {
            case "enforce": return String(localized: "强制加密（enforce）")
            case "testing": return String(localized: "只做测试（testing）")
            case "none": return String(localized: "未启用（none）")
            default: return step.detail
            }
        case ("mtaStsFetch", .absent), ("tlsRptLookup", .absent):
            return String(localized: "对方没有设置")
        case (_, .stopped):
            return [step.detail, String(localized: "没做完")].compactMap { $0 }.joined(separator: "\n")
        default:
            return step.detail
        }
    }

    static func duration(_ milliseconds: Int) -> String {
        if milliseconds < 1 { return String(localized: "< 1 毫秒") }
        if milliseconds < 1000 { return String(localized: "\(milliseconds) 毫秒") }
        return String(format: String(localized: "%.1f 秒"), Double(milliseconds) / 1000)
    }

    static func stateName(_ state: DeliveryReport.State) -> String {
        switch state {
        case .running: return String(localized: "进行中")
        case .succeeded: return String(localized: "成功")
        case .failed: return String(localized: "失败")
        case .absent: return String(localized: "没有")
        case .stopped: return String(localized: "没做完")
        }
    }

    static func mark(_ state: DeliveryReport.State) -> String {
        switch state {
        case .succeeded: return "✓"
        case .failed: return "✗"
        default: return "·"
        }
    }
}
