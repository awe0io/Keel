import SwiftUI
import UIKit

/// Haptics, all through one switch (Settings → 触感反馈).
@MainActor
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
}

extension Color {
    static let keelBackground = Color(uiColor: .systemGroupedBackground)
    static let keelSurface = Color(uiColor: .secondarySystemGroupedBackground)
}
