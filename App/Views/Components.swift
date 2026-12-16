import JMAP
import KeelCore
import SwiftUI

/// A status card: colored dot, status, one line of explanation.
struct StatusCard: View {
    let color: Color
    let title: String
    var detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Circle().fill(color).frame(width: 8, height: 8)
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(color)
            }
            if let detail {
                Text(detail).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

/// An empty state in the upper third of the space, like the system apps.
struct EmptyState: View {
    let title: String
    let systemImage: String
    var detail: String?

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: systemImage)
        } description: {
            if let detail { Text(detail) }
        }
        .inUpperThird()
        .allowsHitTesting(false)
    }
}

extension View {
    /// An empty state in the upper third: 12% down from the top. Only as
    /// tall as it is: `ContentUnavailableView` fills the height and centres
    /// itself, which put it below the middle (the user's screenshot).
    /// Scrolls when it doesn't fit (small phone, largest text, a low
    /// detent), so its button stays reachable.
    func inUpperThird() -> some View {
        GeometryReader { proxy in
            ScrollView {
                fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .padding(.top, proxy.size.height * 0.12)
                    .frame(minHeight: proxy.size.height, alignment: .top)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    /// The one action of an empty state: the system's prominent glass
    /// capsule on iOS 26 (blue with white; grey with blue hardly showed on
    /// a dark sheet), a filled one before.
    /// The label of the one submit button of a sheet or a sign-in step:
    /// a centred capsule about 220 wide and 44 tall, never full width.
    func submitLabel() -> some View {
        font(.body.weight(.semibold))
            .padding(.vertical, 4)
            .frame(minWidth: 188)
    }

    @ViewBuilder
    func prominentGlassButton() -> some View {
        if #available(iOS 26.0, *) {
            buttonStyle(.glassProminent).buttonBorderShape(.capsule)
        } else {
            buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
        }
    }
}

/// The first letter of a name in a circle.
struct Avatar: View {
    let address: EmailAddress?
    var size: CGFloat = 36

    var body: some View {
        let name = address?.displayName ?? "?"
        Text(String(name.prefix(1)).uppercased())
            .font(.system(size: size * 0.42, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: size, height: size)
            .background(Color(uiColor: .tertiarySystemFill), in: Circle())
            .accessibilityHidden(true)
    }
}

/// The undo bar at the bottom of a list.
struct UndoBar: View {
    let title: String
    let undo: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text(title).font(.subheadline).lineLimit(1)
            Spacer(minLength: 8)
            Button("撤销", action: undo)
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
        }
        .padding(.leading, 20)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        // As tall as the offline bar: the two take the same place (#68).
        .frame(minHeight: 44)
        .floatingGlass(in: Capsule())
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .slideTransition(from: .bottom)
    }
}

/// Shown at the bottom of the message list when the device has no network
/// path, with a direct link to the app's system settings page.
struct OfflineBar: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "wifi.slash")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.red)
            Text("离线，检查网络连接")
                .font(.subheadline)
                .lineLimit(1)
            Spacer(minLength: 8)
            Button {
                Feedback.selection()
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    openURL(url)
                }
            } label: {
                Text("设置")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Color.keelAccentSoft, in: Capsule())
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(minHeight: 44)
        .floatingGlass(in: Capsule())
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .slideTransition(from: .bottom)
    }
}

/// A note at the top of the screen; goes away on its own or on a tap.
struct ToastView: View {
    let toast: Toast
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(toast.message).font(.subheadline).lineLimit(3)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .floatingGlass(in: Capsule())
        .padding(.horizontal, 16)
        .onTapGesture(perform: dismiss)
        .task(id: toast.id) {
            // VoiceOver says it: nothing has focus up there.
            AccessibilityNotification.Announcement(toast.message).post()
            // Replaced by another toast: this task is cancelled, and must
            // not take the new one away with it.
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            dismiss()
        }
        .slideTransition(from: .top)
        .accessibilityAddTraits(.isButton)
    }

    private var symbol: String {
        switch toast.kind {
        case .error: "exclamationmark.circle.fill"
        case .info: "info.circle.fill"
        case .success: "checkmark.circle.fill"
        }
    }

    private var tint: Color {
        switch toast.kind {
        case .error: .red
        case .info: .blue
        case .success: .green
        }
    }
}

extension EmailBodyPart {
    var symbol: String {
        let type = type.lowercased()
        if type.hasPrefix("image/") { return "photo" }
        if type == "application/pdf" { return "doc.richtext" }
        if type.hasPrefix("text/") { return "doc.text" }
        if type.contains("zip") || type.contains("compressed") { return "doc.zipper" }
        if type.hasPrefix("audio/") { return "waveform" }
        if type.hasPrefix("video/") { return "film" }
        if type.contains("calendar") { return "calendar" }
        return "doc"
    }
}

/// Bars and banners slide in from their edge; with Reduce Motion they
/// only fade.
private struct SlideTransition: ViewModifier {
    let edge: Edge
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.transition(reduceMotion ? .opacity : .move(edge: edge).combined(with: .opacity))
    }
}

extension View {
    func slideTransition(from edge: Edge) -> some View {
        modifier(SlideTransition(edge: edge))
    }
}
