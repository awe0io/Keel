import Foundation
import JMAP

/// A Stalwart (or other JMAP) server found for an address.
public struct DiscoveredServer: Sendable, Equatable {
    public var baseURL: URL
    public var sessionURL: URL
    /// "Stalwart v1.0.0", when the server says.
    public var implementation: String?
    public var isStalwart: Bool
    public var oauth: OAuthMetadata?

    public init(
        baseURL: URL, sessionURL: URL, implementation: String?, isStalwart: Bool, oauth: OAuthMetadata?
    ) {
        self.baseURL = baseURL
        self.sessionURL = sessionURL
        self.implementation = implementation
        self.isStalwart = isStalwart
        self.oauth = oauth
    }

    /// The host the session (and so a password) is on, when the server
    /// redirected there from the one typed: the sign-in screen names it
    /// before a password goes to it (#73).
    public var redirectedHost: String? {
        guard let typed = baseURL.host()?.lowercased(), let session = sessionURL.host()?.lowercased(),
            typed != session
        else { return nil }
        return session
    }
}

public enum DiscoveryError: Error, Sendable, Equatable, LocalizedError {
    case invalidAddress
    case notFound(tried: [String])
    case notJMAP(String)

    public var errorDescription: String? {
        switch self {
        case .invalidAddress: return String(localized: "邮箱地址或服务器地址不对")
        case .notFound(let tried): return String(localized: "在 \(tried.joined(separator: String(localized: "、"))) 都没找到 Stalwart，请手动填写服务器地址")
        case .notJMAP(let host): return String(localized: "\(host) 不是 Stalwart 服务器")
        }
    }
}

/// Finds the server for an address. Stalwart answers `/jmap/session` even
/// without credentials (capabilities, no accounts), which tells it apart from
/// other servers before the user types a password.
public struct ServerDiscovery: Sendable {
    let transport: HTTPTransport

    public init(transport: HTTPTransport = URLSessionTransport()) {
        self.transport = transport
    }

    /// Base URLs to try, most likely first.
    public static func candidates(email: String, server: String?) -> [URL] {
        if let server = server?.trimmingCharacters(in: .whitespacesAndNewlines), !server.isEmpty {
            return normalize(server).map { [$0] } ?? []
        }
        guard let domain = domain(of: email) else { return [] }
        return ["mail.\(domain)", domain, "jmap.\(domain)"].compactMap { normalize($0) }
    }

    public static func domain(of email: String) -> String? {
        let parts = email.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "@")
        guard parts.count == 2, let domain = parts.last, domain.contains("."), !parts[0].isEmpty else { return nil }
        return domain.lowercased()
    }

    /// `mail.example.com`, `https://mail.example.com/jmap/session`, or
    /// `http://127.0.0.1:18890` → scheme, host and port only. HTTPS unless the
    /// user typed `http://`.
    public static func normalize(_ input: String) -> URL? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        guard var components = URLComponents(string: text), let host = components.host, !host.isEmpty,
            components.scheme == "https" || components.scheme == "http"
        else { return nil }
        components.path = ""
        components.query = nil
        components.fragment = nil
        components.user = nil
        components.password = nil
        components.host = host.lowercased()
        return components.url
    }

    public func discover(email: String, server: String?) async throws -> DiscoveredServer {
        let candidates = Self.candidates(email: email, server: server)
        guard !candidates.isEmpty else { throw DiscoveryError.invalidAddress }
        var lastError: Error?
        for base in candidates {
            do {
                return try await probe(base)
            } catch {
                lastError = error
            }
        }
        if candidates.count == 1, let lastError { throw lastError }
        throw DiscoveryError.notFound(tried: candidates.compactMap(\.host))
    }

    public func probe(_ base: URL) async throws -> DiscoveredServer {
        var found: (URL, Session?)?
        var lastError: Error = DiscoveryError.notJMAP(base.host ?? base.absoluteString)
        for path in ["jmap/session", ".well-known/jmap"] {
            var request = URLRequest(url: base.appending(path: path))
            request.timeoutInterval = 8
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            do {
                let (data, response) = try await transport.data(for: request)
                let sessionURL = response.url ?? request.url!
                // Redirected from HTTPS to plain HTTP: the password would go
                // out unencrypted to an address the user never typed.
                if base.scheme?.lowercased() == "https", sessionURL.scheme?.lowercased() != "https" {
                    lastError = JMAPError.transport(String(localized: "服务器把连接转到了不加密的地址，为了安全没有继续"))
                    break
                }
                if response.statusCode == 200, let session = try? JMAPCoding.decoder.decode(Session.self, from: data) {
                    found = (sessionURL, session)
                    break
                }
                if response.statusCode == 401 {
                    found = (sessionURL, nil)
                    break
                }
            } catch let error as URLError {
                lastError = JMAPError.transport(JMAPClient.describe(error))
                // An unreachable host will not answer the second path either.
                break
            } catch {
                lastError = error
            }
        }
        guard let found else { throw lastError }
        let (sessionURL, session) = found
        let oauth = try? await OAuthClient(transport: transport).metadata(for: base)
        let isStalwart =
            session?.isStalwart == true
            || (oauth?.registrationEndpoint?.path == "/auth/register" && oauth?.authorizationEndpoint.path == "/login")
        return DiscoveredServer(
            baseURL: base,
            sessionURL: sessionURL,
            implementation: session?.serverImplementation,
            isStalwart: isStalwart,
            oauth: oauth
        )
    }
}
