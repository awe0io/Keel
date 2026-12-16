import AuthenticationServices
import Foundation
import JMAP
import KeelCore
import Observation

/// Finding the server, then signing in with Stalwart's OAuth or a password.
@Observable
@MainActor
final class SignInModel {
    var email = ""
    var server = ""
    var username = ""
    var password = ""
    var showsServerField = false
    var usesPassword = false

    private(set) var found: DiscoveredServer?
    private(set) var isWorking = false
    private(set) var error: String?
    /// The address was looked up and nothing was found there.
    private(set) var triedDiscovery = false
    /// Signing in again to the account already on this device.
    let existing: AccountConfig?

    init(email: String = "", existing: AccountConfig? = nil) {
        self.existing = existing
        self.email = existing?.email ?? email
        if let existing {
            server = existing.baseURL.absoluteString
            showsServerField = true
            if case .password = existing.auth {
                username = existing.username
                usesPassword = true
            }
        }
    }

    var canContinue: Bool {
        !isWorking && (ServerDiscovery.domain(of: email) != nil)
    }

    var canSignInWithPassword: Bool {
        !isWorking && found != nil && !password.isEmpty
    }

    var offersOAuth: Bool { found?.oauth?.supportsKeelSignIn == true }

    /// A login name other than the address was given.
    var usernameDiffers: Bool {
        let name = username.trimmingCharacters(in: .whitespaces)
        return !name.isEmpty && name.caseInsensitiveCompare(email.trimmingCharacters(in: .whitespaces)) != .orderedSame
    }

    /// Editing the address or server means looking again.
    func addressChanged() {
        found = nil
        error = nil
    }

    /// Back to the address: the server is found from it again.
    func startOver() {
        addressChanged()
        triedDiscovery = false
        showsServerField = false
        server = ""
    }

    /// The server is given by hand.
    func chooseServer() {
        found = nil
        error = nil
        showsServerField = true
    }

    /// Typing again after a failed attempt.
    func clearError() {
        error = nil
    }

    /// Something went wrong after signing in (saving the account).
    func failed(_ error: Error) {
        self.error = error.localizedDescription
    }

    func findServer() async {
        // Return on an address that is not complete yet: nothing to look up.
        guard ServerDiscovery.domain(of: email) != nil else {
            error = String(localized: "邮箱地址还没写完整")
            return
        }
        isWorking = true
        error = nil
        defer { isWorking = false }
        do {
            let server = try await ServerDiscovery().discover(email: email, server: showsServerField ? server : nil)
            found = server
            usesPassword = !(server.oauth?.supportsKeelSignIn ?? false)
            // Signing in again: the way the account signed in before.
            if let existing, case .password = existing.auth { usesPassword = true }
            if !showsServerField, let host = server.baseURL.host() { self.server = host }
        } catch {
            self.error = error.localizedDescription
            triedDiscovery = !showsServerField
            showsServerField = true
        }
    }

    /// Signing in again has to land on the same account: its drafts and
    /// cache stay, and must not end up under someone else.
    private func isSameAccount(_ config: AccountConfig) -> Bool {
        guard let existing else { return true }
        let same = config.isSameAccount(as: existing)
        if !same { error = String(localized: "这是另一个账号，不是 \(existing.email)。要添加它，请在设置里点右上角的 +。") }
        return same
    }

    func signInWithPassword() async -> (AccountConfig, Credential)? {
        guard let found else { return nil }
        isWorking = true
        error = nil
        defer { isWorking = false }
        let email = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let typed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = typed.isEmpty ? email : typed
        let client = JMAPClient(
            sessionURL: found.sessionURL, authenticator: BasicAuthenticator(username: user, password: password))
        do {
            let session = try await client.fetchSession()
            let config = AccountConfig(
                email: email, username: user, displayName: session.username, baseURL: found.baseURL,
                sessionURL: found.sessionURL, auth: .password, serverImplementation: found.implementation)
            guard isSameAccount(config) else { return nil }
            return (config, .password(password))
        } catch JMAPError.unauthorized {
            // Stalwart bans addresses that keep failing: stop and let the user fix it.
            error = String(localized: "用户名或密码不对。开了两步验证的账号要用应用密码。")
        } catch {
            self.error = error.localizedDescription
        }
        return nil
    }

    func signInWithOAuth(_ authenticate: (URL) async throws -> URL) async -> (AccountConfig, Credential)? {
        guard let found, let metadata = found.oauth else { return nil }
        isWorking = true
        error = nil
        defer { isWorking = false }
        let oauth = OAuthClient()
        let email = email.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let clientId = try await oauth.register(with: metadata)
            let pkce = PKCE.generate()
            let state = PKCE.randomString(bytes: 16)
            let url = oauth.authorizationURL(
                metadata: metadata, clientId: clientId, pkce: pkce, state: state, loginHint: email)
            let callback = try await authenticate(url)
            let code = try OAuthClient.code(
                from: callback, state: state, issuer: metadata.issuer,
                requiresIssuer: metadata.authorizationResponseIssParameterSupported == true)
            let tokens = try await oauth.exchange(code: code, pkce: pkce, clientId: clientId, metadata: metadata)
            let client = JMAPClient(
                sessionURL: found.sessionURL, authenticator: BearerAuthenticator(token: tokens.accessToken))
            let session = try await client.fetchSession()
            let config = AccountConfig(
                email: email, username: session.username, displayName: session.username, baseURL: found.baseURL,
                sessionURL: found.sessionURL,
                auth: .oauth(clientId: clientId, metadata: OAuthMetadataSnapshot(metadata)),
                serverImplementation: found.implementation)
            guard isSameAccount(config) else { return nil }
            return (config, .oauth(tokens))
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            // The user closed the sheet; nothing to say.
        } catch {
            self.error = error.localizedDescription
        }
        return nil
    }
}
