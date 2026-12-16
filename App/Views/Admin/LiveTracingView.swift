import JMAP
import KeelAdmin
import SwiftUI

/// Stalwart's live tracing (enterprise): what the server does, event by
/// event, as it happens. Keywords and key = value filters narrow it on the
/// server; a kind menu and "this connection" narrow what shows here.
/// Newest on top; the list can be held still while events keep coming.
struct LiveTracingView: View {
    let model: AdminModel

    enum Status: Equatable {
        case idle, running, stopped
        case interrupted(String)
        case refused(title: String, detail: String?)
    }

    struct Filter: Hashable, Identifiable {
        let key: String
        let value: String
        var id: String { key }
    }

    /// What the kind menu narrows to, by the event's name.
    enum Kind: String, CaseIterable, Identifiable {
        case all, problems, smtp, delivery, auth, security
        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: return String(localized: "全部")
            case .problems: return String(localized: "出错的")
            case .smtp: return String(localized: "SMTP 收信")
            case .delivery: return String(localized: "投递")
            case .auth: return String(localized: "登录认证")
            case .security: return String(localized: "安全")
            }
        }

        func matches(_ event: TraceEvent) -> Bool {
            switch self {
            case .all: return true
            case .problems: return TraceEventRow.tone(event.event) == .red
            case .smtp: return event.event.hasPrefix("smtp.")
            case .delivery: return event.event.hasPrefix("delivery.") || event.event.hasPrefix("queue.")
            case .auth: return event.event.hasPrefix("auth.")
            case .security: return event.event.hasPrefix("security.") || event.event.hasPrefix("spam.")
            }
        }
    }

    static let limit = 1000

    @AppStorage("liveTracingKeywords") private var keywords = ""
    @State private var filters: [Filter] = []
    @State private var events: [TraceEvent] = []
    /// Arrived but not shown yet: held while paused, or until the next
    /// redraw (a few times a second, not once an event).
    @State private var waiting: [TraceEvent] = []
    @State private var dropped = 0
    @State private var paused = false
    @State private var kind = Kind.all
    @State private var span: String?
    @State private var status = Status.idle
    @State private var task: Task<Void, Never>?
    /// The event whose page is open on top: the stream keeps going under it.
    @State private var opened: TraceEvent?
    @State private var addingFilter = false
    @FocusState private var editing: Bool
    @Environment(\.scenePhase) private var scenePhase

    private var isRunning: Bool { status == .running }

    private var shown: [TraceEvent] {
        events.filter { kind.matches($0) && (span == nil || $0.spanId == span) }
    }

    var body: some View {
        List {
            Section {
                TextField("关键字（可不填）", text: $keywords)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .focused($editing)
                    .onSubmit { if !isRunning { start() } }
                    .disabled(isRunning)
                ForEach(filters) { filter in
                    HStack {
                        Text(keyLabel(filter.key)).foregroundStyle(.secondary)
                        Spacer()
                        Text(filter.value).lineLimit(1)
                    }
                    .deleteDisabled(isRunning)
                }
                .onDelete { filters.remove(atOffsets: $0) }
                if !isRunning {
                    Button {
                        addingFilter = true
                    } label: {
                        Label("添加筛选", systemImage: "plus.circle")
                    }
                }
            } footer: {
                Text("只收含关键字、且符合筛选的事件。改条件要先停止。")
            }
            Section {
                Button {
                    isRunning ? stop() : start()
                } label: {
                    Text(isRunning ? String(localized: "停止") : String(localized: "开始追踪")).submitLabel()
                }
                .prominentGlassButton()
                .frame(maxWidth: .infinity)
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
            if status != .idle {
                Section {
                    summary
                    if let span {
                        Button {
                            self.span = nil
                        } label: {
                            HStack {
                                Text("只看连接 \(String(span.suffix(8)))").foregroundStyle(.blue)
                                Spacer()
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityLabel("不再只看这个连接")
                    }
                }
                Section {
                    ForEach(shown) { event in
                        Button {
                            opened = event
                        } label: {
                            HStack {
                                TraceEventRow(event: event, label: eventLabel(event.event))
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                } header: {
                    HStack {
                        Text("\(shown.count) 条").monospacedDigit()
                        Spacer()
                        Menu {
                            Picker("类别", selection: $kind) {
                                ForEach(Kind.allCases) { Text($0.title).tag($0) }
                            }
                        } label: {
                            Label(kind.title, systemImage: "line.3.horizontal.decrease")
                                .font(.footnote)
                        }
                        .textCase(nil)
                    }
                } footer: {
                    if dropped > 0 {
                        Text("只留最新 \(Self.limit) 条，更早的 \(dropped) 条已丢掉。")
                    }
                }
            }
        }
        .navigationTitle("实时追踪")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $opened) { event in
            TraceEventView(event: event, schema: model.schema) { span = $0 }
        }
        // Gone for good, not just under an event's page: the stream ends.
        .onDisappear { if opened == nil { task?.cancel() } }
        .overlay(alignment: .bottom) {
            if paused && !waiting.isEmpty {
                Button {
                    resume()
                } label: {
                    Label("新到 \(waiting.count) 条", systemImage: "arrow.up")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
                .floatingGlass(in: Capsule())
                .padding(.bottom, 12)
            }
        }
        .toolbar {
            if isRunning {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        if paused { resume() } else { paused = true }
                    } label: {
                        Label(paused ? String(localized: "继续滚动") : String(localized: "暂停滚动"), systemImage: paused ? "play.fill" : "pause.fill")
                    }
                }
            }
            if !isRunning && !events.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: text(shown), preview: SharePreview("实时追踪")) {
                        Label("分享", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
        .sheet(isPresented: $addingFilter) {
            AddTraceFilterView(keys: model.schema?.enumCases("Key") ?? []) { filter in
                filters.removeAll { $0.key == filter.key }
                filters.append(filter)
            }
            .presentationDetents([.medium])
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background && isRunning {
                task?.cancel()
                flush()
                status = .interrupted(String(localized: "Keel 切到了后台，追踪停了。"))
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
                Text(paused ? String(localized: "已暂停滚动，仍在接收") : String(localized: "正在接收"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.blue)
            }
        case .stopped:
            StatusCard(color: .blue, title: String(localized: "已停止"))
        case .interrupted(let why):
            StatusCard(color: .red, title: String(localized: "追踪中断"), detail: why)
        case .refused(let title, let detail):
            StatusCard(color: .red, title: title, detail: detail)
        }
    }

    // MARK: Streaming

    private func start() {
        editing = false
        task?.cancel()
        events = []
        waiting = []
        dropped = 0
        paused = false
        span = nil
        status = .running
        Feedback.selection()
        let keywords = self.keywords
        let filters = self.filters.map { (key: $0.key, value: $0.value) }
        task = Task {
            // Redraws a few times a second, however fast events come.
            let redraw = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(300))
                    if !paused { flush() }
                }
            }
            defer { redraw.cancel() }
            do {
                for try await batch in try await model.service.liveTracing(keywords: keywords, filters: filters) {
                    waiting += batch
                    // Held too long while paused: the oldest go.
                    if waiting.count > Self.limit {
                        dropped += waiting.count - Self.limit
                        waiting.removeFirst(waiting.count - Self.limit)
                    }
                }
                guard !Task.isCancelled else { return }
                flush()
                status = .interrupted(String(localized: "服务器断开了连接，可以再开始一次。"))
            } catch {
                guard !Task.isCancelled else { return }
                flush()
                status = Self.status(for: error)
            }
        }
    }

    private func stop() {
        task?.cancel()
        task = nil
        flush()
        paused = false
        status = .stopped
    }

    private func resume() {
        paused = false
        flush()
    }

    /// What waited goes on top, newest first; no more than `limit` kept.
    private func flush() {
        guard !waiting.isEmpty else { return }
        events.insert(contentsOf: waiting.reversed(), at: 0)
        waiting = []
        if events.count > Self.limit {
            dropped += events.count - Self.limit
            events.removeLast(events.count - Self.limit)
        }
    }

    static func status(for error: Error) -> Status {
        switch error {
        case JMAPError.http(403, _), JMAPError.unauthorized:
            return .refused(title: String(localized: "这个账号不能看实时追踪"), detail: String(localized: "要有“实时追踪”权限。"))
        case JMAPError.http(404, _):
            return .refused(title: String(localized: "服务器没有开放实时追踪"), detail: String(localized: "可能不是企业版，或者反向代理没放行 /api/live/。"))
        case JMAPError.http(400, let problem):
            return .refused(title: String(localized: "服务器不接受这些条件"), detail: problem?.detail)
        default:
            return .interrupted(error.localizedDescription)
        }
    }

    // MARK: Text

    private func eventLabel(_ name: String) -> String {
        model.schema?.enumCases("EventType").first { $0.name == name }?.label ?? name
    }

    private func keyLabel(_ key: String) -> String {
        model.schema?.enumCases("Key").first { $0.name == key }?.label ?? key
    }

    private func text(_ events: [TraceEvent]) -> String {
        events.reversed().map { event in
            let time = event.timestamp.map(JMAPCoding.formatDate) ?? ""
            let values = event.values.map { "\($0.key)=\($0.value.text)" }.joined(separator: " ")
            return "\(time) \(event.event) \(values)"
        }.joined(separator: "\n")
    }
}

/// An event in the list: a dot for how it went, its name, when, and a few
/// of its values.
struct TraceEventRow: View {
    let event: TraceEvent
    let label: String

    enum Tone { case red, green, blue }

    /// Red for failures and refusals, green for success, blue for the rest.
    static func tone(_ name: String) -> Tone {
        let words = name.split(whereSeparator: { $0 == "." || $0 == "-" }).map(String.init)
        let bad: Set<String> = [
            "error", "failed", "fail", "failure", "invalid", "rejected", "reject", "denied", "banned", "blocked",
            "timeout", "refused", "unauthorized", "abort", "aborted", "panic", "spam", "temp", "perm",
        ]
        let good: Set<String> = ["success", "succeeded", "ok", "accepted", "delivered", "completed", "valid", "pass"]
        if words.contains(where: bad.contains) { return .red }
        if words.contains(where: good.contains) { return .green }
        return .blue
    }

    private var color: Color {
        switch Self.tone(event.event) {
        case .red: return .red
        case .green: return .green
        case .blue: return .blue
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle().fill(color).frame(width: 8, height: 8)
                Text(label).font(.subheadline).lineLimit(1)
                Spacer(minLength: 4)
                if let time = event.timestamp {
                    Text(time.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute().second()))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            let summary = event.summary
            if !summary.isEmpty {
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.leading, 16)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Everything an event carries; nested events open the same way.
struct TraceEventView: View {
    let event: TraceEvent
    let schema: AdminSchema?
    /// "Only this connection": the event's span.
    var onlySpan: ((String) -> Void)?
    @Environment(\.dismiss) private var dismiss

    private var type: EnumCase? {
        schema?.enumCases("EventType").first { $0.name == event.event }
    }

    var body: some View {
        List {
            Section {
                LabeledContent("事件") {
                    Text(event.event).font(.footnote.monospaced()).textSelection(.enabled)
                }
                if let time = event.timestamp {
                    LabeledContent("时间", value: time.formatted(date: .abbreviated, time: .standard))
                }
            } footer: {
                if let explanation = type?.explanation { Text(explanation) }
            }
            Section {
                ForEach(Array(event.values.enumerated()), id: \.offset) { _, item in
                    TraceValueRow(label: keyLabel(item.key), value: item.value, schema: schema)
                }
            }
            if let span = event.spanId, let onlySpan {
                Section {
                    Button("只看这个连接的事件") {
                        onlySpan(span)
                        dismiss()
                    }
                }
            }
        }
        .navigationTitle(type?.label ?? event.event)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Clipboard.copy(([event.event] + event.values.map { "\($0.key)=\($0.value.text)" })
                        .joined(separator: "\n"))
                    Feedback.success()
                } label: {
                    Label("拷贝", systemImage: "doc.on.doc")
                }
            }
        }
    }

    private func keyLabel(_ key: String) -> String {
        schema?.enumCases("Key").first { $0.name == key }?.label ?? key
    }
}

private struct TraceValueRow: View {
    let label: String
    let value: TraceValue
    let schema: AdminSchema?

    var body: some View {
        switch value {
        case .event(let name, let values):
            NavigationLink {
                TraceEventView(event: TraceEvent(id: 0, event: name, timestamp: nil, values: values), schema: schema)
            } label: {
                LabeledContent(label) {
                    Text(schema?.enumCases("EventType").first { $0.name == name }?.label ?? name).lineLimit(1)
                }
            }
        case .list(let items) where items.count > 1:
            VStack(alignment: .leading, spacing: 4) {
                Text(label).foregroundStyle(.secondary).font(.footnote)
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    Text(item.text).textSelection(.enabled)
                }
            }
            .contextMenu { copy }
        default:
            LabeledContent(label) {
                Text(value.text).multilineTextAlignment(.trailing).textSelection(.enabled)
            }
            .contextMenu { copy }
        }
    }

    private var copy: some View {
        Button {
            Clipboard.copy(value.text)
        } label: {
            Label("拷贝", systemImage: "doc.on.doc")
        }
    }
}

/// A key from the server's list, and the value it must have.
private struct AddTraceFilterView: View {
    let keys: [EnumCase]
    let add: (LiveTracingView.Filter) -> Void
    @State private var key = "remoteIp"
    @State private var value = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Picker("键", selection: $key) {
                    ForEach(keys) { Text($0.label).tag($0.name) }
                }
                TextField("值", text: $value)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit(save)
            }
            .navigationTitle("添加筛选")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("添加", action: save)
                        .disabled(value.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private func save() {
        let value = value.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return }
        add(LiveTracingView.Filter(key: key, value: value))
        dismiss()
    }
}
