import KeelAdmin
import SwiftUI

@main
struct KeelApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var app = AppModel()
    @State private var network = NetworkMonitor()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // The server's settings pages come in English: they're translated
        // only when Keel itself shows in Chinese (#6).
        AdminText.chinese = Bundle.main.preferredLocalizations.first?.hasPrefix("zh") ?? true
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(app)
                .environment(network)
                #if DEBUG
                .preferredColorScheme(UITestLaunch.current?.colorScheme)
                #endif
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { AppModel.scheduleBackgroundRefresh() }
        }
        .backgroundTask(.appRefresh(AppModel.refreshTask)) {
            await app.refreshInBackground()
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var app
    @Environment(NetworkMonitor.self) private var network
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsSignIn = false
    /// This window's scene session: links go to the window they came to.
    @State private var sceneSession: String?

    var body: some View {
        Group {
            if let account = app.account {
                AccountRootView(account: account)
                    .id(account.config.id)
            } else {
                ZStack {
                    Color.keelBackground.ignoresSafeArea()
                    if showsSignIn {
                        SignInView()
                            .transition(
                                reduceMotion
                                    ? .opacity
                                    : .asymmetric(
                                        insertion: .move(edge: .trailing).combined(with: .opacity),
                                        removal: .opacity))
                    } else {
                        WelcomeView {
                            withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : Motion.gentle) {
                                showsSignIn = true
                            }
                        }
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .asymmetric(
                                    insertion: .opacity,
                                    removal: .move(edge: .leading).combined(with: .opacity)))
                    }
                }
            }
        }
        .onChange(of: app.account == nil) { _, signedOut in
            if signedOut { showsSignIn = false }
        }
        .onChange(of: app.account == nil, initial: true) { _, signedOut in
            guard signedOut else { return }
            QuickActions.update(signedIn: false, tempMail: false)
            WidgetBridge.publish(.signedOut)
        }
        .background(SceneSessionReader { sceneSession = $0 })
        .environment(\.sceneSession, sceneSession)
        .onOpenURL { AppActions.shared.post(url: $0, scene: sceneSession) }
        .onChange(of: AppActions.shared.pending, initial: true) { route() }
        .onChange(of: sceneSession) { route() }
        .onChange(of: network.isOnline) { wasOnline, isOnline in
            if !wasOnline, isOnline {
                app.account?.networkBecameAvailable()
            }
        }
    }

    /// A link for another account switches to it first; the account's view
    /// takes it from there. Signed out, there is nothing to open.
    private func route() {
        let actions = AppActions.shared
        guard let pending = actions.pending, pending.isFor(scene: sceneSession) else { return }
        let link = pending.link
        guard let current = app.account else {
            actions.pending = nil
            return
        }
        guard let id = link.account, id != current.config.id else { return }
        guard app.accounts.contains(where: { $0.config.id == id }) else {
            // Signed out of since: its mail isn't here any more.
            actions.pending = PendingLink(link: .inbox(account: nil), scene: pending.scene)
            return
        }
        app.select(id)
        // Refused (still sending): stay, and drop it.
        if app.account?.config.id != id { actions.pending = nil }
    }
}
