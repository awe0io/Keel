import KeelCore
import SwiftUI
import WidgetKit

@main
struct KeelWidgets: WidgetBundle {
    var body: some Widget {
        InboxWidget()
    }
}

/// The inbox of the account on screen in Keel: its unread count and newest
/// mail, from what the app last saw. It never connects on its own.
struct InboxWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetSnapshot.kind, provider: InboxProvider()) { entry in
            InboxWidgetView(entry: entry)
                .containerBackground(for: .widget) { Color(uiColor: .secondarySystemGroupedBackground) }
        }
        .configurationDisplayName(String(localized: "收件箱"))
        .description(String(localized: "未读数和最新的邮件。"))
        .supportedFamilies([
            .systemSmall, .systemMedium, .systemLarge, .accessoryCircular, .accessoryRectangular, .accessoryInline,
        ])
    }
}

struct InboxEntry: TimelineEntry {
    let date: Date
    /// Nil when the app hasn't written one (never opened, or built without
    /// the app group).
    let snapshot: WidgetSnapshot?
}

struct InboxProvider: TimelineProvider {
    func placeholder(in context: Context) -> InboxEntry {
        InboxEntry(date: .now, snapshot: .sample)
    }

    func getSnapshot(in context: Context, completion: @escaping (InboxEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : current(at: .now))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<InboxEntry>) -> Void) {
        // The app reloads it whenever the inbox changes. Past midnight the
        // times say 昨天 instead of 14:32, so draw it again then.
        let now = Date.now
        let midnight = Calendar.current.nextDate(
            after: now, matching: DateComponents(hour: 0, minute: 0), matchingPolicy: .nextTime)
            ?? now.addingTimeInterval(86_400)
        completion(Timeline(entries: [current(at: now), current(at: midnight)], policy: .after(midnight)))
    }

    private func current(at date: Date) -> InboxEntry {
        InboxEntry(date: date, snapshot: WidgetStore.shared()?.load())
    }
}

extension WidgetSnapshot {
    /// The widget gallery's picture: made-up mail, no one's real inbox.
    static let sample = WidgetSnapshot(
        accountId: UUID(), accountEmail: "", unread: 3,
        messages: [
            Message(
                id: "1", sender: String(localized: "设计组"), subject: String(localized: "周五评审的议程"), receivedAt: .now.addingTimeInterval(-600),
                isUnread: true, isFlagged: true, hasAttachment: false),
            Message(
                id: "2", sender: String(localized: "账单"), subject: String(localized: "12 月账单已出"), receivedAt: .now.addingTimeInterval(-5_400),
                isUnread: true, isFlagged: false, hasAttachment: true),
            Message(
                id: "3", sender: String(localized: "王凯"), subject: String(localized: "Re: 周末爬山"), receivedAt: .now.addingTimeInterval(-9_000),
                isUnread: true, isFlagged: false, hasAttachment: false),
            Message(
                id: "4", sender: String(localized: "物业"), subject: String(localized: "停水通知"), receivedAt: .now.addingTimeInterval(-90_000),
                isUnread: false, isFlagged: false, hasAttachment: false),
            Message(
                id: "5", sender: String(localized: "读书会"), subject: String(localized: "下次读什么"), receivedAt: .now.addingTimeInterval(-180_000),
                isUnread: false, isFlagged: false, hasAttachment: false),
            Message(
                id: "6", sender: String(localized: "旅行社"), subject: String(localized: "行程单"), receivedAt: .now.addingTimeInterval(-260_000),
                isUnread: false, isFlagged: false, hasAttachment: true),
        ])
}

struct InboxWidgetView: View {
    let entry: InboxEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .accessoryCircular: circular
        case .accessoryRectangular: rectangular
        case .accessoryInline: inline
        default: home
        }
    }

    private var snapshot: WidgetSnapshot? { entry.snapshot }
    private var unread: Int { snapshot?.unread ?? 0 }

    private var inboxLink: URL {
        AppLink.inbox(account: snapshot?.accountId).url
    }

    // MARK: Home screen

    @ViewBuilder
    private var home: some View {
        if let snapshot, snapshot.isSignedIn {
            Group {
                switch family {
                case .systemSmall: small(snapshot)
                case .systemLarge: list(snapshot, rows: 6)
                default: list(snapshot, rows: 3)
                }
            }
            .widgetURL(inboxLink)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                header
                Spacer(minLength: 0)
                Text(snapshot == nil ? String(localized: "打开 Keel 一次，这里就会显示收件箱") : String(localized: "登录 Keel 后，这里显示收件箱"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .widgetURL(inboxLink)
        }
    }

    private var header: some View {
        Label("收件箱", systemImage: "tray")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .labelStyle(.titleAndIcon)
    }

    private func small(_ snapshot: WidgetSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Spacer(minLength: 4)
            Text(unread, format: .number)
                .font(.system(size: 34, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(unread > 0 ? Color.blue : Color.primary)
                .widgetAccentable()
                .contentTransition(.numericText())
            Text(unread > 0 ? String(localized: "封未读") : String(localized: "没有未读"))
                .font(.footnote)
                .foregroundStyle(.secondary)
            if let latest = snapshot.messages.first {
                Spacer(minLength: 4)
                Text(latest.sender)
                    .font(.footnote.weight(latest.isUnread ? .semibold : .regular))
                    .lineLimit(1)
                    .privacySensitive()
                Text(latest.subject)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .privacySensitive()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func list(_ snapshot: WidgetSnapshot, rows: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                header
                Spacer(minLength: 8)
                if unread > 0 {
                    Text("\(unread) 封未读")
                        .font(.footnote.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(Color.blue)
                        .widgetAccentable()
                }
            }
            if snapshot.messages.isEmpty {
                Spacer(minLength: 0)
                Text("收件箱是空的")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                Spacer(minLength: 0)
            } else {
                ForEach(snapshot.messages.prefix(rows)) { message in
                    if let account = snapshot.accountId {
                        Link(destination: AppLink.email(account: account, id: message.id).url) {
                            MessageLine(message: message, now: entry.date)
                        }
                    } else {
                        MessageLine(message: message, now: entry.date)
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: Lock screen

    private var circular: some View {
        ZStack {
            AccessoryWidgetBackground()
            VStack(spacing: 0) {
                Image(systemName: "envelope")
                    .font(.caption)
                Text(unread, format: .number)
                    .font(.headline)
                    .monospacedDigit()
                    .minimumScaleFactor(0.6)
            }
        }
        .widgetURL(inboxLink)
        .accessibilityLabel("\(unread) 封未读")
    }

    private var rectangular: some View {
        VStack(alignment: .leading, spacing: 1) {
            Label(unread > 0 ? String(localized: "\(unread) 封未读") : String(localized: "没有未读"), systemImage: "envelope")
                .font(.headline)
                .monospacedDigit()
                .widgetAccentable()
            if let latest = snapshot?.messages.first(where: \.isUnread) {
                Text(latest.sender)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .privacySensitive()
                Text(latest.subject)
                    .font(.subheadline)
                    .lineLimit(1)
                    .privacySensitive()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .widgetURL(inboxLink)
    }

    private var inline: some View {
        Label(unread > 0 ? String(localized: "\(unread) 封未读") : String(localized: "没有未读"), systemImage: "envelope")
            .monospacedDigit()
            .widgetURL(inboxLink)
    }
}

/// A message in the medium and large widgets: who and when, then what.
private struct MessageLine: View {
    let message: WidgetSnapshot.Message
    let now: Date

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Circle()
                .fill(message.isUnread ? Color.blue : Color.clear)
                .frame(width: 8, height: 8)
                .padding(.top, 5)
                .widgetAccentable()
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(message.sender)
                        .font(.subheadline.weight(message.isUnread ? .semibold : .regular))
                        .lineLimit(1)
                        .privacySensitive()
                    Spacer(minLength: 4)
                    if message.isFlagged {
                        Image(systemName: "flag.fill").font(.caption2).foregroundStyle(.orange)
                    }
                    if message.hasAttachment {
                        Image(systemName: "paperclip").font(.caption2).foregroundStyle(.secondary)
                    }
                    Text(MailDateFormatter.listString(for: message.receivedAt, now: now))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Text(message.subject)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .privacySensitive()
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(
            [message.isUnread ? String(localized: "未读") : nil, message.isFlagged ? String(localized: "旗标") : nil, message.hasAttachment ? String(localized: "有附件") : nil]
                .compactMap { $0 }.joined(separator: String(localized: "，")))
    }
}
