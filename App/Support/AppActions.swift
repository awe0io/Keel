import KeelCore
import Observation
import SwiftUI
import UIKit
import UserNotifications
import WidgetKit

/// A link into the app and the window it came to (its scene session),
/// so with several windows on iPad that one acts on it.
struct PendingLink: Equatable {
    var link: AppLink
    var scene: String?

    /// Whether the window with this scene session takes it.
    func isFor(scene other: String?) -> Bool {
        scene == nil || scene == other
    }
}

/// Links into the app waiting to be acted on: from the widget (`keel://`)
/// and the home-screen quick actions. The views take the one meant for
/// them and clear it, so one that comes before the app is ready (a cold
/// launch) still lands.
@Observable
@MainActor
final class AppActions {
    static let shared = AppActions()

    var pending: PendingLink?
    /// When the last one came, to drop the same one coming twice: a link is
    /// delivered both to the scene delegate and to `onOpenURL`.
    @ObservationIgnored private var last: (link: AppLink, at: Date)?

    func post(_ link: AppLink, scene: String?) {
        if let last, last.link == link, Date().timeIntervalSince(last.at) < 1 { return }
        last = (link, Date())
        pending = PendingLink(link: link, scene: scene)
    }

    func post(url: URL, scene: String?) {
        if let link = AppLink(url: url) { post(link, scene: scene) }
    }
}

extension EnvironmentValues {
    /// The scene session of the window a view is in, once it is in one.
    @Entry var sceneSession: String?
}

/// Reports the scene session of the window it is put in.
struct SceneSessionReader: UIViewRepresentable {
    let found: (String?) -> Void

    func makeUIView(context: Context) -> Probe {
        Probe(found: found)
    }

    func updateUIView(_ probe: Probe, context: Context) {
        probe.found = found
    }

    final class Probe: UIView {
        var found: (String?) -> Void

        init(found: @escaping (String?) -> Void) {
            self.found = found
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            isHidden = true
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            let id = window?.windowScene?.session.persistentIdentifier
            // Not during the view update that put it there.
            DispatchQueue.main.async { [found] in found(id) }
        }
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
            item(.compose, String(localized: "写邮件"), symbol: "square.and.pencil"),
            item(.search, String(localized: "搜索邮件"), symbol: "magnifyingglass"),
        ]
        if tempMail {
            items.append(item(.newTempAddress, String(localized: "生成临时邮箱"), subtitle: String(localized: "生成后自动拷贝"), symbol: "timer"))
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
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    /// A new-mail notification tapped: opens that message.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard let link = response.notification.request.content.userInfo["link"] as? String,
            let url = URL(string: link)
        else { return }
        await MainActor.run { AppActions.shared.post(url: url, scene: nil) }
    }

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
        let id = session.persistentIdentifier
        if let item = connectionOptions.shortcutItem {
            Task { @MainActor in Self.perform(item, scene: id) }
        }
        if let url = connectionOptions.urlContexts.first?.url {
            Task { @MainActor in AppActions.shared.post(url: url, scene: id) }
        }
    }

    func windowScene(
        _ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void
    ) {
        let link = AppLink(string: shortcutItem.type)
        let id = windowScene.session.persistentIdentifier
        Task { @MainActor in Self.perform(shortcutItem, scene: id) }
        completionHandler(link != nil)
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        guard let url = URLContexts.first?.url else { return }
        let id = scene.session.persistentIdentifier
        Task { @MainActor in AppActions.shared.post(url: url, scene: id) }
    }

    @MainActor
    private static func perform(_ item: UIApplicationShortcutItem, scene: String) {
        if let link = AppLink(string: item.type) { AppActions.shared.post(link, scene: scene) }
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
            do {
                try store.save(snapshot)
                WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshot.kind)
            } catch {
                // Not on disk: the same snapshot is written again next time,
                // not skipped as done, or the widget keeps an old account's
                // mail after signing out (#73).
                Task { @MainActor in if written == snapshot { written = nil } }
            }
        }
    }
}

@MainActor
enum Presentation {
    /// What is presented over the window (its scene session; nil: the
    /// foreground key window), bottom first: sheets and what they show.
    static func presented(in scene: String?) -> [UIViewController] {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { windowScene in
                if let scene { return windowScene.session.persistentIdentifier == scene }
                // A quick action arrives before the scene turns active.
                return windowScene.activationState == .foregroundActive
                    || windowScene.activationState == .foregroundInactive
            }
            .flatMap(\.windows)
            .filter { scene != nil || $0.isKeyWindow }
        var chain: [UIViewController] = []
        for window in windows {
            var next = window.rootViewController?.presentedViewController
            while let presented = next {
                chain.append(presented)
                next = presented.presentedViewController
            }
        }
        return chain
    }

    /// A sheet is over the window that a link can't close (the composer,
    /// signing in) and that would block another.
    static func showsSheet(in scene: String?) -> Bool {
        !presented(in: scene).isEmpty
    }

    /// Until the sheets being closed are gone (UIKit won't present another
    /// meanwhile), for at most 1.5 seconds.
    static func waitForDismissals(in scene: String?) async {
        for _ in 0..<30 {
            guard presented(in: scene).contains(where: \.isBeingDismissed) else { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }
}
