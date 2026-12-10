import SwiftUI

@main
struct KeelApp: App {
    @State private var app = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(app)
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        if let account = app.account {
            MailRootView(account: account)
                .id(account.config.id)
        } else {
            SignInView()
        }
    }
}
