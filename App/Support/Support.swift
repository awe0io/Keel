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

    /// A filter chip: Liquid Glass, filled with the filter's own colour
    /// while selected. The coloured glass carries one id across the row,
    /// so picking another chip moves that glass over to it (stretching
    /// through the ones between, its colour turning on the way) instead of
    /// switching colours in place. Without `morphs` (Reduce Motion) each
    /// chip keeps its own glass and only the colour fades.
    @ViewBuilder
    func chipGlass(
        selected: Bool, color: Color, id: String, in namespace: Namespace.ID, morphs: Bool
    ) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(
                selected ? .regular.tint(color).interactive() : .regular.interactive(),
                in: Capsule()
            )
            .glassEffectID(selected && morphs ? "selected-chip" : id, in: namespace)
        } else {
            self.background {
                if selected && morphs {
                    Capsule().fill(color)
                        .matchedGeometryEffect(id: "selected-chip", in: namespace)
                } else if selected {
                    Capsule().fill(color)
                        .transition(.opacity)
                } else {
                    Capsule().fill(.ultraThinMaterial)
                }
            }
        }
    }

    /// Opens as a zoom out of the toolbar button `id` names (iOS 26): the
    /// button's glass grows into the sheet and shrinks back into it.
    @ViewBuilder
    func zoomed(from id: String?, in namespace: Namespace.ID?) -> some View {
        if #available(iOS 26.0, *), let id, let namespace {
            self.navigationTransition(.zoom(sourceID: id, in: namespace))
        } else {
            self
        }
    }
}

extension CustomizableToolbarContent {
    /// Where a sheet zooms out of (see `zoomed(from:in:)`).
    @ToolbarContentBuilder
    func zoomSource(_ id: String, in namespace: Namespace.ID?) -> some ToolbarContent {
        if #available(iOS 26.0, *), let namespace {
            self.matchedTransitionSource(id: id, in: namespace)
        } else {
            self
        }
    }
}

extension EnvironmentValues {
    /// The namespace sheets zoom out of their toolbar buttons in.
    @Entry var sheetZoom: Namespace.ID?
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
