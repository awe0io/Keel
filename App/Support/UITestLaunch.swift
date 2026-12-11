#if DEBUG
import Foundation
import KeelCore
import SwiftUI

/// The UI tests (CI screenshots) launch the app with these in the
/// environment. It then signs in with a password into a throwaway store:
/// nothing from an earlier run, nothing written to the keychain.
struct UITestLaunch {
    var server: String
    var email: String
    var password: String
    var signsIn: Bool
    var startsOffline: Bool
    var colorScheme: ColorScheme

    static let current: UITestLaunch? = {
        let env = ProcessInfo.processInfo.environment
        guard let server = env["KEEL_UITEST_SERVER"] else { return nil }
        return UITestLaunch(
            server: server,
            email: env["KEEL_UITEST_EMAIL"] ?? "",
            password: env["KEEL_UITEST_PASSWORD"] ?? "",
            signsIn: env["KEEL_UITEST_SIGNED_OUT"] == nil,
            startsOffline: env["KEEL_UITEST_OFFLINE"] != nil,
            colorScheme: env["KEEL_UITEST_APPEARANCE"] == "dark" ? .dark : .light
        )
    }()

    func makeStore() -> AccountStore {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "keel-uitest-\(UUID().uuidString)", directoryHint: .isDirectory)
        return AccountStore(directory: directory, secrets: InMemorySecretStore())
    }
}

extension AppModel {
    /// The same steps as the sign-in screen with “改用应用密码”.
    func signIn(for launch: UITestLaunch) async {
        let model = SignInModel(email: launch.email)
        model.server = launch.server
        model.showsServerField = true
        await model.findServer()
        model.usesPassword = true
        model.password = launch.password
        guard let result = await model.signInWithPassword() else { return }
        try? didSignIn(result.0, credential: result.1)
    }
}
#endif
