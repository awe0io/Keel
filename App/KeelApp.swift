import SwiftUI

@main
struct KeelApp: App {
    @State private var app = AppModel()
    @State private var network = NetworkMonitor()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(app)
                .environment(network)
                #if DEBUG
                .preferredColorScheme(UITestLaunch.current?.colorScheme)
                #endif
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var app
    @Environment(NetworkMonitor.self) private var network
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsSignIn = false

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
        .onChange(of: network.isOnline) { wasOnline, isOnline in
            if !wasOnline, isOnline {
                app.account?.networkBecameAvailable()
            }
        }
    }
}
