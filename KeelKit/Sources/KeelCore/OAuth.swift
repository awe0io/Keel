import CryptoKit
import Foundation
import JMAP

/// Authorization server metadata (RFC 8414), as Stalwart publishes it at
/// `/.well-known/oauth-authorization-server`.
public struct OAuthMetadata: Codable, Sendable, Equatable {
    public var issuer: String
    public var authorizationEndpoint: URL
    public var tokenEndpoint: URL
    public var registrationEndpoint: URL?
    public var revocationEndpoint: URL?
    public var deviceAuthorizationEndpoint: URL?
    public var codeChallengeMethodsSupported: [String]?
    public var scopesSupported: [String]?
    public var authorizationResponseIssParameterSupported: Bool?

    enum CodingKeys: String, CodingKey {
        case issuer
        case authorizationEndpoint = "authorization_endpoint"
        case tokenEndpoint = "token_endpoint"
        case registrationEndpoint = "registration_endpoint"
        case revocationEndpoint = "revocation_endpoint"
        case deviceAuthorizationEndpoint = "device_authorization_endpoint"
        case codeChallengeMethodsSupported = "code_challenge_methods_supported"
        case scopesSupported = "scopes_supported"
        case authorizationResponseIssParameterSupported = "authorization_response_iss_parameter_supported"
    }

    /// Keel signs in with a dynamically registered public client and PKCE.
    public var supportsKeelSignIn: Bool {
        registrationEndpoint != nil && (codeChallengeMethodsSupported ?? ["S256"]).contains("S256")
    }

    /// Stalwart grants its own scope, which the rules, app passwords and the
    /// admin need.
    public var offersManagement: Bool {
        scopesSupported?.contains(OAuthClient.managementScope) == true
    }
}

public struct OAuthTokens: Codable, Sendable, Equatable {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Date
    public var scope: String?

    public init(accessToken: String, refreshToken: String?, expiresAt: Date, scope: String? = nil) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.scope = scope
    }

    public func expires(within interval: TimeInterval, now: Date = Date()) -> Bool {
        expiresAt.timeIntervalSince(now) < interval
    }
}

/// Proof Key for Code Exchange (RFC 7636), S256 only, which is all Stalwart takes.
public struct PKCE: Sendable, Equatable {
    public let verifier: String
    public let challenge: String

    public init(verifier: String) {
        self.verifier = verifier
        challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    public static func generate() -> PKCE {
        PKCE(verifier: randomString(bytes: 48))
    }

    public static func randomString(bytes count: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return base64URL(Data(bytes))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

public enum OAuthError: Error, Sendable, Equatable, LocalizedError {
    case notSupported
    case registrationFailed(String)
    case server(code: String, description: String?)
    case stateMismatch
    case issuerMismatch
    case missingCode
    case invalidResponse
    /// The server's sign-in metadata names another server, or plain HTTP.
    case untrustedServer

    public var errorDescription: String? {
        switch self {
        case .notSupported: return String(localized: "这台服务器没有开启 OAuth 登录，请改用应用密码")
        case .registrationFailed(let detail): return String(localized: "服务器拒绝注册 Keel：\(detail)")
        case .server(let code, let description):
            if code == "access_denied" { return String(localized: "你取消了授权") }
            if code == "invalid_grant" { return String(localized: "登录已过期，请重新登录") }
            return description ?? String(localized: "登录失败（\(code)）")
        case .stateMismatch, .issuerMismatch: return String(localized: "登录回调对不上，请重试")
        case .missingCode: return String(localized: "服务器没有返回授权码")
        case .invalidResponse: return String(localized: "看不懂服务器的登录回应")
        case .untrustedServer: return String(localized: "服务器的登录设置和它的地址对不上，为了安全没有用 OAuth 登录")
        }
    }
}

/// The OAuth steps Keel needs against Stalwart: anonymous dynamic client
/// registration, the authorization code flow with PKCE, and refresh.
public struct OAuthClient: Sendable {
    /// Stalwart only accepts loopback or a private-use scheme with a dot.
    public static let redirectURI = "one.darker.keel:/oauth/callback"
    public static let callbackScheme = "one.darker.keel"
    public static let mailScope = "openid urn:ietf:params:oauth:scope:mail"
    /// Without it Stalwart drops `urn:stalwart:jmap` from the session and
    /// limits the token to mail: no rules, app passwords or admin, whatever
    /// the account may do with a password.
    public static let managementScope = "urn:stalwart:oauth:scope:full"

    /// What Keel asks for: mail, and Stalwart's own scope where it is offered.
    public static func scope(for metadata: OAuthMetadata) -> String {
        metadata.offersManagement ? "\(mailScope) \(managementScope)" : mailScope
    }

    let transport: HTTPTransport

    public init(transport: HTTPTransport = URLSessionTransport()) {
        self.transport = transport
    }

    public func metadata(for baseURL: URL) async throws -> OAuthMetadata {
        var request = URLRequest(url: baseURL.appending(path: ".well-known/oauth-authorization-server"))
        request.timeoutInterval = 10
        let (data, response) = try await transport.data(for: request)
        guard response.statusCode == 200 else { throw OAuthError.notSupported }
        guard let metadata = try? JSONDecoder().decode(OAuthMetadata.self, from: data) else {
            throw OAuthError.notSupported
        }
        guard Self.trusts(metadata, from: baseURL, answeredBy: response.url) else {
            throw OAuthError.untrustedServer
        }
        return metadata
    }

    /// Metadata that holds together (RFC 8414 §3.3): every endpoint is on
    /// the `issuer`'s origin, whether or not the issuer is the server asked
    /// (Stalwart names its public URL, which may be another name for the
    /// server than the one typed; the sign-in screen shows it then).
    /// Nothing in it drops to plain HTTP. Otherwise the sign-in page, the
    /// code and the tokens could go to a third party the callback's `iss`
    /// would not tell apart.
    static func trusts(_ metadata: OAuthMetadata, from base: URL, answeredBy answered: URL?) -> Bool {
        guard let issuer = URL(string: metadata.issuer),
            let scheme = issuer.scheme?.lowercased(), issuer.host != nil,
            issuer.path.isEmpty || issuer.path == "/", issuer.query == nil, issuer.fragment == nil
        else { return false }
        let endpoints = [metadata.authorizationEndpoint, metadata.tokenEndpoint]
            + [metadata.registrationEndpoint, metadata.revocationEndpoint].compactMap { $0 }
        guard endpoints.allSatisfy({ Origin.same($0, issuer) }) else { return false }
        if base.scheme?.lowercased() == "https" || scheme == "https" {
            guard scheme == "https", endpoints.allSatisfy({ $0.scheme?.lowercased() == "https" }) else { return false }
        }
        return true
    }

    /// Registers Keel as a public client. Stalwart stores nothing: the
    /// registration is encoded in the returned `swc1.` client id, so it can be
    /// kept and reused for the server.
    public func register(with metadata: OAuthMetadata) async throws -> String {
        guard let endpoint = metadata.registrationEndpoint else { throw OAuthError.notSupported }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: JSONValue = [
            "client_name": "Keel",
            "redirect_uris": [.string(Self.redirectURI)],
            "token_endpoint_auth_method": "none",
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "scope": .string(Self.scope(for: metadata)),
        ]
        request.httpBody = try JMAPCoding.encoder.encode(body)
        // Not on to wherever a redirect points: the endpoint was checked
        // against the issuer, a redirect target wasn't.
        let (data, _) = try await transport.data(for: request, followRedirects: false)
        let reply = try? JMAPCoding.decoder.decode(JSONValue.self, from: data)
        if let clientId = reply?["client_id"]?.stringValue { return clientId }
        let detail = reply?["error_description"]?.stringValue ?? reply?["error"]?.stringValue ?? String(localized: "未知错误")
        throw OAuthError.registrationFailed(detail)
    }

    public func authorizationURL(
        metadata: OAuthMetadata, clientId: String, pkce: PKCE, state: String, loginHint: String?
    ) -> URL {
        var components = URLComponents(url: metadata.authorizationEndpoint, resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientId),
            URLQueryItem(name: "redirect_uri", value: Self.redirectURI),
            URLQueryItem(name: "scope", value: Self.scope(for: metadata)),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]
        if let loginHint, !loginHint.isEmpty { items.append(URLQueryItem(name: "login_hint", value: loginHint)) }
        components.queryItems = (components.queryItems ?? []) + items
        return components.url!
    }

    /// Reads the code out of the redirect, checking `state` and `iss`
    /// (RFC 9207): when sent, and required when the server says it sends
    /// it (Stalwart does), so a response without it is not taken.
    public static func code(
        from callback: URL, state expectedState: String, issuer: String, requiresIssuer: Bool = false
    ) throws -> String {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }
        if let error = value("error") {
            throw OAuthError.server(code: error, description: value("error_description"))
        }
        guard value("state") == expectedState else { throw OAuthError.stateMismatch }
        if let iss = value("iss") {
            guard iss == issuer else { throw OAuthError.issuerMismatch }
        } else if requiresIssuer {
            throw OAuthError.issuerMismatch
        }
        guard let code = value("code"), !code.isEmpty else { throw OAuthError.missingCode }
        return code
    }

    public func exchange(code: String, pkce: PKCE, clientId: String, metadata: OAuthMetadata) async throws
        -> OAuthTokens
    {
        try await tokenRequest(
            metadata: metadata,
            form: [
                "grant_type": "authorization_code",
                "code": code,
                "redirect_uri": Self.redirectURI,
                "client_id": clientId,
                "code_verifier": pkce.verifier,
            ],
            previousRefreshToken: nil
        )
    }

    /// Refresh tokens rotate: the old one is dead after this call, and using
    /// it again revokes the whole grant. Callers must store the result before
    /// anything else uses it, and never refresh twice at once.
    public func refresh(_ tokens: OAuthTokens, clientId: String, metadata: OAuthMetadata) async throws
        -> OAuthTokens
    {
        guard let refreshToken = tokens.refreshToken else {
            throw OAuthError.server(code: "invalid_grant", description: nil)
        }
        return try await tokenRequest(
            metadata: metadata,
            form: ["grant_type": "refresh_token", "refresh_token": refreshToken, "client_id": clientId],
            previousRefreshToken: refreshToken
        )
    }

    /// Signing out: tells the server the token is no longer wanted
    /// (RFC 7009). Best effort; an error changes nothing on the device.
    public func revoke(_ token: String, hint: String, clientId: String, metadata: OAuthMetadata) async throws {
        guard let endpoint = metadata.revocationEndpoint else { return }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(
            Self.formEncode(["token": token, "token_type_hint": hint, "client_id": clientId]).utf8)
        let (_, response) = try await transport.data(for: request, followRedirects: false)
        guard response.statusCode == 200 else { throw OAuthError.server(code: "http_\(response.statusCode)", description: nil) }
    }

    private func tokenRequest(metadata: OAuthMetadata, form: [String: String], previousRefreshToken: String?)
        async throws -> OAuthTokens
    {
        var request = URLRequest(url: metadata.tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(Self.formEncode(form).utf8)
        // Not followed: a 307 or 308 would carry the code verifier or the
        // refresh token in the body to wherever it points.
        let (data, response) = try await transport.data(for: request, followRedirects: false)
        if (300..<400).contains(response.statusCode) { throw OAuthError.invalidResponse }
        let decoded = try? JMAPCoding.decoder.decode(JSONValue.self, from: data)
        // A 401 is the client or grant turned down (RFC 6749 §5.2), even
        // from a proxy that answers without OAuth's JSON: signing in again is
        // the only way on, not another refresh (#73).
        if response.statusCode == 401 {
            throw OAuthError.server(
                code: decoded?["error"]?.stringValue ?? "invalid_client",
                description: decoded?["error_description"]?.stringValue)
        }
        guard let reply = decoded else { throw OAuthError.invalidResponse }
        if response.statusCode != 200 || reply["error"] != nil {
            throw OAuthError.server(
                code: reply["error"]?.stringValue ?? "http_\(response.statusCode)",
                description: reply["error_description"]?.stringValue
            )
        }
        guard let access = reply["access_token"]?.stringValue else { throw OAuthError.invalidResponse }
        let lifetime = reply["expires_in"]?.intValue ?? 3600
        return OAuthTokens(
            accessToken: access,
            refreshToken: reply["refresh_token"]?.stringValue ?? previousRefreshToken,
            expiresAt: Date().addingTimeInterval(TimeInterval(lifetime)),
            scope: reply["scope"]?.stringValue
        )
    }

    static func formEncode(_ form: [String: String]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return form.keys.sorted().map { key in
            let value = form[key] ?? ""
            return "\(key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key)="
                + (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)
        }.joined(separator: "&")
    }
}

/// Bearer authentication that refreshes its token before it expires and
/// after a 401, one refresh at a time, storing each new token before use.
public actor OAuthAuthenticator: Authenticator {
    private var tokens: OAuthTokens
    private let clientId: String
    private let metadata: OAuthMetadata
    private let client: OAuthClient
    private let store: @Sendable (OAuthTokens) throws -> Void
    private var refreshing: Task<(tokens: OAuthTokens, saved: Bool), Error>?
    /// The tokens the refresh under way started from.
    private var refreshingFrom: OAuthTokens?
    /// The current tokens are not in the keychain yet (the write failed).
    /// Stalwart revokes the grant when an old refresh token comes back, so
    /// keep trying until they are.
    private var unsaved = false

    public init(
        tokens: OAuthTokens, clientId: String, metadata: OAuthMetadata, client: OAuthClient = OAuthClient(),
        store: @escaping @Sendable (OAuthTokens) throws -> Void
    ) {
        self.tokens = tokens
        self.clientId = clientId
        self.metadata = metadata
        self.client = client
        self.store = store
    }

    public func authorizationHeader() async throws -> String {
        if unsaved { unsaved = (try? store(tokens)) == nil }
        if tokens.expires(within: 60) {
            try await refresh()
        }
        return "Bearer \(tokens.accessToken)"
    }

    public func recoverFromUnauthorized(rejected header: String) async throws -> Bool {
        // Another request may already have refreshed while this one waited.
        if header != "Bearer \(tokens.accessToken)" { return true }
        guard tokens.refreshToken != nil else { return false }
        try await refresh()
        return true
    }

    private func refresh() async throws {
        do {
            try await refreshOnce()
        } catch OAuthError.server(let code, _) where Self.signInAgainCodes.contains(code) {
            // The refresh token expired or the grant was revoked: retrying
            // cannot help, only signing in again can.
            throw JMAPError.unauthorized
        }
    }

    static let signInAgainCodes: Set<String> = ["invalid_grant", "invalid_client", "unauthorized_client"]

    private func refreshOnce() async throws {
        if let refreshing {
            let from = refreshingFrom
            // Whoever resumes first clears it, so a later refresh starts anew
            // instead of reusing this finished one.
            defer { if self.refreshing == refreshing { self.refreshing = nil } }
            adopt(try await refreshing.value, replacing: from)
            return
        }
        let current = tokens
        refreshingFrom = current
        // Stored before anyone uses them. A failed write cannot undo the
        // refresh (the old refresh token is spent), so use them anyway and
        // retry the write on the next request.
        let task = Task { [client, clientId, metadata, store] in
            let fresh = try await client.refresh(current, clientId: clientId, metadata: metadata)
            return (tokens: fresh, saved: (try? store(fresh)) != nil)
        }
        refreshing = task
        defer { if refreshing == task { refreshing = nil } }
        adopt(try await task.value, replacing: current)
    }

    /// Takes a refresh's tokens, unless a later refresh already replaced
    /// the ones it started from: those are newer, and their rotated refresh
    /// token must not be lost. Whoever resumes first (the request that
    /// started it, or one waiting on it) takes them.
    private func adopt(_ result: (tokens: OAuthTokens, saved: Bool), replacing previous: OAuthTokens?) {
        guard tokens == previous else { return }
        tokens = result.tokens
        unsaved = !result.saved
    }
}
