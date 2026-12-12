import KeelCore
import Observation
import UIKit
import WidgetKit

/// Links into the app waiting to be acted on: from the widget (`keel://`)
/// and the home-screen quick actions. The views take the one meant for
/// them and clear it, so one that comes before the app is ready (a cold
/// launch) still lands.
@Observable
@MainActor
final class AppActions {
    static let shared = AppActions()

    var pending: AppLink?
    /// When the last one came, to drop the same one coming twice: a link is
    /// delivered both to the scene delegate and to `onOpenURL`.
    @ObservationIgnored private var last: (link: AppLink, at: Date)?

    func post(_ link: AppLink) {
        if let last, last.link == link, Date().timeIntervalSince(last.at) < 1 { return }
        last = (link, Date())
        pending = link
    }

    func post(url: URL) {
        if let link = AppLink(url: url) { post(link) }
    }
}

/// The quick actions on the app icon: only while signed in, and the
/// temporary address only for accounts that have them.
@MainActor
enum QuickActions {
    static func update(signedIn: Bool, tempMail: Bool) {
        guard signedIn else {
            UIApplication.shared.shortcutItems = []
            return
        }
        var items = [
            item(.compose, "写邮件", symbol: "square.and.pencil"),
            item(.search, "搜索邮件", symbol: "magnifyingglass"),
        ]
        if tempMail {
            items.append(item(.newTempAddress, "生成临时邮箱", subtitle: "生成后自动拷贝", symbol: "timer"))
        }
        UIApplication.shared.shortcutItems = items
    }

    private static func item(_ link: AppLink, _ title: String, subtitle: String? = nil, symbol: String)
        -> UIApplicationShortcutItem
    {
        UIApplicationShortcutItem(
            type: link.url.absoluteString, localizedTitle: title, localizedSubtitle: subtitle,
            icon: UIApplicationShortcutIcon(systemImageName: symbol))
    }
}

/// Hands the scene delegate below to SwiftUI's scenes: quick actions only
/// reach a scene delegate.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

final class SceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(
        _ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions
    ) {
        // A cold launch from a quick action or a link.
        if let item = connectionOptions.shortcutItem {
            Task { @MainActor in Self.perform(item) }
        }
        if let url = connectionOptions.urlContexts.first?.url {
            Task { @MainActor in AppActions.shared.post(url: url) }
        }
    }

    func windowScene(
        _ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void
    ) {
        let link = AppLink(string: shortcutItem.type)
        Task { @MainActor in Self.perform(shortcutItem) }
        completionHandler(link != nil)
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        guard let url = URLContexts.first?.url else { return }
        Task { @MainActor in AppActions.shared.post(url: url) }
    }

    @MainActor
    private static func perform(_ item: UIApplicationShortcutItem) {
        if let link = AppLink(string: item.type) { AppActions.shared.post(link) }
    }
}

/// Writes the inbox for the widget when it changes, and has it redrawn.
@MainActor
enum WidgetBridge {
    private static var written: WidgetSnapshot?
    private static let queue = DispatchQueue(label: "one.darker.keel.widget", qos: .utility)

    static func publish(_ snapshot: WidgetSnapshot) {
        #if DEBUG
        if UITestLaunch.current != nil { return }
        #endif
        guard snapshot != written, let store = WidgetStore.shared() else { return }
        written = snapshot
        queue.async {
            try? store.save(snapshot)
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshot.kind)
        }
    }
}

@MainActor
enum Presentation {
    /// Something is presented over the active window: a sheet that a link
    /// can't close (the composer, signing in) and that would block another.
    static var showsSheet: Bool {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
            .contains { window in
                guard window.isKeyWindow, let presented = window.rootViewController?.presentedViewController
                else { return false }
                // One just closed to make way doesn't count.
                return !presented.isBeingDismissed
            }
    }
}
