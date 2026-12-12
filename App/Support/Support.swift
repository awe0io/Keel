import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Haptics, all through one switch (Settings → 触感反馈).
@MainActor
/// Copies stay on this device (no Handoff to the Mac), and a code
/// clears itself once it is no use.
enum Clipboard {
    static func copy(_ text: String, expiresIn seconds: TimeInterval? = nil) {
        var options: [UIPasteboard.OptionsKey: Any] = [.localOnly: true]
        if let seconds { options[.expirationDate] = Date().addingTimeInterval(seconds) }
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: text]], options: options)
    }
}

enum Feedback {
    static let key = "haptics"

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? true
    }

    static func selection() {
        guard isEnabled else { return }
        UISelectionFeedbackGenerator().selectionChanged()
    }

    static func success() {
        guard isEnabled else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    static func warning() {
        guard isEnabled else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }
}

/// Animation values, named by use.
enum Motion {
    static let snappy = Animation.spring(response: 0.25, dampingFraction: 0.9)
    static let standard = Animation.easeInOut(duration: 0.22)
    static let gentle = Animation.spring(response: 0.36, dampingFraction: 0.85)
}

extension View {
    /// Native Liquid Glass on iOS 26; a material on earlier systems.
    @ViewBuilder
    func floatingGlass<S: Shape>(in shape: S) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.interactive(), in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape)
        }
    }

    /// A filter chip: Liquid Glass, tinted with the accent while selected.
    @ViewBuilder
    func chipGlass(selected: Bool) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(
                selected ? .regular.tint(Color.accentColor.opacity(0.22)).interactive() : .regular.interactive(),
                in: Capsule())
        } else if selected {
            self.background(Color.keelAccentSoft, in: Capsule())
        } else {
            self.background(.ultraThinMaterial, in: Capsule())
        }
    }
}

private struct HidesTabBarWhenCompact: ViewModifier {
    let pushed: Bool
    @Environment(\.horizontalSizeClass) private var sizeClass

    func body(content: Content) -> some View {
        content.toolbar(sizeClass == .compact && pushed ? .hidden : .automatic, for: .tabBar)
    }
}

extension View {
    /// On iPhone the tabs stay on the first page of each; a list or a
    /// message pushed over it has the screen's bottom to itself.
    ///
    /// Set on the navigation stack, from whether anything is pushed: on a
    /// pushed page itself the tabs only vanish once it is in and pop back
    /// once it is gone, instead of going with the page.
    func hidesTabBarWhenCompact(pushed: Bool) -> some View {
        modifier(HidesTabBarWhenCompact(pushed: pushed))
    }
}

/// Glass shapes drawn together, so they render as one layer of glass.
struct GlassGroup<Content: View>: View {
    var spacing: CGFloat = 4
    @ViewBuilder let content: Content

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
    }
}

extension Color {
    static let keelBackground = Color(uiColor: .systemGroupedBackground)
    static let keelSurface = Color(uiColor: .secondarySystemGroupedBackground)
    static let keelAccentSoft = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0x0B / 255.0, green: 0x1D / 255.0, blue: 0x33 / 255.0, alpha: 1)
                : UIColor(red: 0xE5 / 255.0, green: 0xF1 / 255.0, blue: 1.0, alpha: 1)
        })
}
