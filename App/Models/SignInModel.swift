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

    init(email: String = "") {
        self.email = email
    }

    var canContinue: Bool {
        !isWorking && (ServerDiscovery.domain(of: email) != nil)
    }

    var canSignInWithPassword: Bool {
        !isWorking && found != nil && !password.isEmpty
    }

    var offersOAuth: Bool { found?.oauth?.supportsKeelSignIn == true }

    /// Editing the address or server means looking again.
    func addressChanged() {
        found = nil
        error = nil
    }

    func findServer() async {
        isWorking = true
        error = nil
        defer { isWorking = false }
        do {
            let server = try await ServerDiscovery().discover(email: email, server: showsServerField ? server : nil)
            found = server
            usesPassword = !(server.oauth?.supportsKeelSignIn ?? false)
            if !showsServerField, let host = server.baseURL.host() { self.server = host }
        } catch {
            self.error = error.localizedDescription
            showsServerField = true
        }
    }

    func signInWithPassword() async -> (AccountConfig, Credential)? {
        guard let found else { return nil }
        isWorking = true
        error = nil
        defer { isWorking = false }
        let user = username.trimmingCharacters(in: .whitespaces).isEmpty ? email : username
        let client = JMAPClient(
            sessionURL: found.sessionURL, authenticator: BasicAuthenticator(username: user, password: password))
        do {
            let session = try await client.fetchSession()
            let config = AccountConfig(
                email: email, username: user, displayName: session.username, baseURL: found.baseURL,
                sessionURL: found.sessionURL, auth: .password, serverImplementation: found.implementation)
            return (config, .password(password))
        } catch JMAPError.unauthorized {
            // Stalwart bans addresses that keep failing: stop and let the user fix it.
            error = "用户名或密码不对。开了两步验证的账号要用应用密码。"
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
        do {
            let clientId = try await oauth.register(with: metadata)
            let pkce = PKCE.generate()
            let state = PKCE.randomString(bytes: 16)
            let url = oauth.authorizationURL(
                metadata: metadata, clientId: clientId, pkce: pkce, state: state, loginHint: email)
            let callback = try await authenticate(url)
            let code = try OAuthClient.code(from: callback, state: state, issuer: metadata.issuer)
            let tokens = try await oauth.exchange(code: code, pkce: pkce, clientId: clientId, metadata: metadata)
            let client = JMAPClient(
                sessionURL: found.sessionURL, authenticator: BearerAuthenticator(token: tokens.accessToken))
            let session = try await client.fetchSession()
            let config = AccountConfig(
                email: email, username: session.username, displayName: session.username, baseURL: found.baseURL,
                sessionURL: found.sessionURL,
                auth: .oauth(clientId: clientId, metadata: OAuthMetadataSnapshot(metadata)),
                serverImplementation: found.implementation)
            return (config, .oauth(tokens))
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            // The user closed the sheet; nothing to say.
        } catch {
            self.error = error.localizedDescription
        }
        return nil
    }
}
