import Foundation

/// Supplies the `Authorization` header.
public protocol Authenticator: Sendable {
    func authorizationHeader() async throws -> String
    /// Called once after a 401 with the header that was rejected. Return true
    /// to retry (for example after refreshing an OAuth token); false gives up.
    func recoverFromUnauthorized(rejected header: String) async throws -> Bool
}

/// HTTP Basic with an account name and a password or app password.
public struct BasicAuthenticator: Authenticator {
    public let username: String
    public let password: String

    public init(username: String, password: String) {
        self.username = username
        self.password = password
    }

    public func authorizationHeader() async throws -> String {
        "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
    }

    public func recoverFromUnauthorized(rejected header: String) async throws -> Bool { false }
}

/// A fixed bearer token.
public struct BearerAuthenticator: Authenticator {
    public let token: String

    public init(token: String) { self.token = token }

    public func authorizationHeader() async throws -> String { "Bearer \(token)" }

    public func recoverFromUnauthorized(rejected header: String) async throws -> Bool { false }
}

/// The network, abstracted so tests can answer with fixtures.
public protocol HTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    /// With `followRedirects: false` a 3xx comes back as the response.
    func data(for request: URLRequest, followRedirects: Bool) async throws -> (Data, HTTPURLResponse)
    func lines(for request: URLRequest) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse)
}

extension HTTPTransport {
    public func data(for request: URLRequest, followRedirects: Bool) async throws -> (Data, HTTPURLResponse) {
        try await data(for: request)
    }
}

/// Stops URLSession from following a redirect, so the caller sees the 3xx.
private final class RedirectBlocker: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Follows redirects, except one that would carry the `Authorization`
/// header to another site: URLSession keeps the header on every hop. That
/// one stops, and the caller sees the 3xx.
final class CredentialRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let from = task.originalRequest?.url ?? response.url
        let credentialed = task.originalRequest?.value(forHTTPHeaderField: "Authorization") != nil
        completionHandler(Self.follows(from: from, to: request.url, credentialed: credentialed) ? request : nil)
    }

    /// Whether a redirect is followed: always without credentials, with
    /// them only to the same origin.
    static func follows(from: URL?, to: URL?, credentialed: Bool) -> Bool {
        guard credentialed else { return true }
        guard let from, let to else { return false }
        return Origin.same(from, to)
    }
}

/// Scheme, host and port: where credentials may go.
public enum Origin {
    public static func same(_ a: URL, _ b: URL) -> Bool {
        guard let aScheme = a.scheme?.lowercased(), let bScheme = b.scheme?.lowercased(),
            let aHost = a.host?.lowercased(), let bHost = b.host?.lowercased()
        else { return false }
        return aScheme == bScheme && aHost == bHost && port(a, aScheme) == port(b, bScheme)
    }

    private static func port(_ url: URL, _ scheme: String) -> Int? {
        url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : nil)
    }
}

public struct URLSessionTransport: HTTPTransport {
    public let session: URLSession

    public init(session: URLSession = URLSessionTransport.ephemeral) { self.session = session }

    /// Mail and tokens pass through here: nothing kept on disk (no URL
    /// cache) and no cookies, unlike `URLSession.shared`.
    public static let ephemeral: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request, delegate: CredentialRedirects())
        guard let http = response as? HTTPURLResponse else {
            throw JMAPError.transport(String(localized: "不是 HTTP 响应"))
        }
        return (data, http)
    }

    public func data(for request: URLRequest, followRedirects: Bool) async throws -> (Data, HTTPURLResponse) {
        guard !followRedirects else { return try await data(for: request) }
        let (data, response) = try await session.data(for: request, delegate: RedirectBlocker())
        guard let http = response as? HTTPURLResponse else {
            throw JMAPError.transport(String(localized: "不是 HTTP 响应"))
        }
        return (data, http)
    }

    public func lines(for request: URLRequest) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse) {
        let (bytes, response) = try await session.bytes(for: request, delegate: CredentialRedirects())
        guard let http = response as? HTTPURLResponse else {
            throw JMAPError.transport(String(localized: "不是 HTTP 响应"))
        }
        let stream = AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                var splitter = EventSourceLineSplitter()
                do {
                    for try await byte in bytes {
                        if let line = splitter.feed(byte) { continuation.yield(line) }
                    }
                    for line in splitter.finish() { continuation.yield(line) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (stream, http)
    }
}

/// Talks JMAP to one server for one set of credentials.
public actor JMAPClient {
    public nonisolated let sessionURL: URL
    private let authenticator: Authenticator
    private let transport: HTTPTransport
    private var endpoints: SessionEndpoints?
    /// The server turned the credentials down for good. Nothing more is
    /// sent with them: Stalwart bans addresses that keep failing.
    private var rejected = false
    private var closed = false
    private var onRejected: (@Sendable () async -> Void)?

    public init(sessionURL: URL, authenticator: Authenticator, transport: HTTPTransport = URLSessionTransport()) {
        self.sessionURL = sessionURL
        self.authenticator = authenticator
        self.transport = transport
    }

    public var session: Session? { endpoints?.session }

    /// Called once, when the credentials are rejected for good (a 401 the
    /// authenticator could not recover from). Every request after that
    /// fails with `.unauthorized` without reaching the server.
    public func whenRejected(_ handler: @escaping @Sendable () async -> Void) {
        onRejected = handler
    }

    public var isRejected: Bool { rejected }

    /// The account is going away (signed out) or has new credentials:
    /// nothing more is sent, and every request after this fails as
    /// cancelled.
    public func close() {
        closed = true
        onRejected = nil
    }

    private func reject() async {
        // Closed meanwhile: its old credentials failing says nothing.
        guard !rejected, !closed else { return }
        rejected = true
        await onRejected?()
    }

    /// The authenticator's header. A credential it can no longer renew (an
    /// OAuth grant revoked or expired) ends the session like a 401 does.
    private func authorizationHeader() async throws -> String {
        do {
            return try await authenticator.authorizationHeader()
        } catch JMAPError.unauthorized {
            // Closed meanwhile: its old credentials failing says nothing.
            if closed { throw JMAPError.cancelled }
            await reject()
            throw JMAPError.unauthorized
        }
    }

    private func recover(rejected header: String) async throws -> Bool {
        do {
            return try await authenticator.recoverFromUnauthorized(rejected: header)
        } catch JMAPError.unauthorized {
            // Closed meanwhile: its old credentials failing says nothing.
            if closed { throw JMAPError.cancelled }
            await reject()
            throw JMAPError.unauthorized
        }
    }

    /// Where credentials may go: the server the account signed in to, and
    /// the endpoints its authenticated session names (the server's to
    /// choose, RFC 8620 §2), never plain HTTP when the session is HTTPS.
    private var trustedOrigins: [URL] = []

    private func trust(_ endpoints: SessionEndpoints) {
        let named = [
            endpoints.apiURL,
            endpoints.uploadURL(accountId: "a"),
            endpoints.downloadURL(accountId: "a", blobId: "b", name: "n", type: "t"),
            endpoints.eventSourceURL(),
        ].compactMap { $0 }
        trustedOrigins = named.filter { url in
            url.scheme?.lowercased() == "https" || url.scheme?.lowercased() == sessionURL.scheme?.lowercased()
        }
    }

    /// Credentials go only to the server the account signed in to and the
    /// endpoints its session names. Anywhere else gets nothing.
    private func checkOrigin(_ url: URL) throws {
        guard Origin.same(url, sessionURL) || trustedOrigins.contains(where: { Origin.same(url, $0) }) else {
            throw JMAPError.transport(
                String(localized: "服务器给的地址在 \(url.host ?? String(localized: "别的网站")) 上，不是 \(sessionURL.host ?? String(localized: "这台服务器"))，没有把登录信息发过去"))
        }
    }

    /// Fetches the session. Throws `.unauthorized` when the credentials are
    /// rejected or the server answers with an anonymous session.
    @discardableResult
    public func fetchSession() async throws -> Session {
        var request = URLRequest(url: sessionURL)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data = try await perform(request)
        let session: Session
        do {
            session = try JMAPCoding.decoder.decode(Session.self, from: data)
        } catch {
            throw JMAPError.invalidSession(String(localized: "这个地址不是 JMAP 服务器"))
        }
        guard session.isAuthenticated else {
            if closed { throw JMAPError.cancelled }
            await reject()
            throw JMAPError.unauthorized
        }
        let fetched = SessionEndpoints(session: session, sessionURL: sessionURL)
        trust(fetched)
        endpoints = fetched
        return session
    }

    /// The session being fetched for `currentEndpoints`, shared by the
    /// requests that need it at once: one fetch, not one each.
    private var sessionFetch: Task<Void, Error>?

    public func currentEndpoints() async throws -> SessionEndpoints {
        if let endpoints { return endpoints }
        if let sessionFetch {
            try await sessionFetch.value
        } else {
            let fetch = Task { _ = try await self.fetchSession() }
            sessionFetch = fetch
            defer { sessionFetch = nil }
            try await fetch.value
        }
        guard let endpoints else { throw JMAPError.invalidSession(String(localized: "没有会话")) }
        return endpoints
    }

    /// Sends the calls in `builder` as one request.
    public func send(_ builder: RequestBuilder) async throws -> Response {
        let endpoints = try await currentEndpoints()
        guard let url = endpoints.apiURL else { throw JMAPError.invalidSession(String(localized: "会话里没有 apiUrl")) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try builder.body()
        let data = try await perform(request, followRedirects: true, safeToRepeat: builder.isReadOnly).0
        let response: Response
        do {
            response = try JMAPCoding.decoder.decode(Response.self, from: data)
        } catch {
            throw JMAPError.decoding("\(error)")
        }
        if response.sessionState != endpoints.session.state {
            // Accounts or capabilities changed; refetch on next use.
            self.endpoints = nil
        }
        return response
    }

    public func upload(_ data: Data, contentType: String, accountId: String) async throws -> UploadResponse {
        let endpoints = try await currentEndpoints()
        guard let url = endpoints.uploadURL(accountId: accountId) else {
            throw JMAPError.invalidSession(String(localized: "会话里没有 uploadUrl"))
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        let body = try await perform(request)
        return try JMAPCoding.decoder.decode(UploadResponse.self, from: body)
    }

    public func download(accountId: String, blobId: String, name: String, type: String) async throws -> Data {
        let endpoints = try await currentEndpoints()
        guard let url = endpoints.downloadURL(accountId: accountId, blobId: blobId, name: name, type: type) else {
            throw JMAPError.invalidSession(String(localized: "会话里没有 downloadUrl"))
        }
        return try await perform(URLRequest(url: url))
    }

    /// Server pushes over EventSource until cancelled or the connection
    /// drops. Reconnecting is the caller's job.
    /// Opens the EventSource stream. Stalwart sends nothing until the first
    /// change or ping (at least 30 s), and URLSession only returns once body
    /// bytes arrive, so this call can wait that long. The subscription exists
    /// as soon as the request reaches the server; no change is lost meanwhile.
    public func stateChanges(ping: Int = 60) async throws -> AsyncThrowingStream<StateChange, Error> {
        let endpoints = try await currentEndpoints()
        guard let url = endpoints.eventSourceURL(types: "*", closeAfter: "no", ping: max(ping, 30)) else {
            throw JMAPError.invalidSession(String(localized: "会话里没有 eventSourceUrl"))
        }
        // Closed on purpose: dropped, not a failure (it is not the
        // credentials, so nobody is asked to sign in again).
        if closed { throw JMAPError.cancelled }
        if rejected { throw JMAPError.unauthorized }
        try checkOrigin(url)
        var request = URLRequest(url: url)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.timeoutInterval = TimeInterval(max(ping, 30) * 2 + 15)
        var header = try await authorizationHeader()
        if closed { throw JMAPError.cancelled }
        request.setValue(header, forHTTPHeaderField: "Authorization")
        var (lines, response) = try await transport.lines(for: request)
        if closed { throw JMAPError.cancelled }
        if response.statusCode == 401, try await recover(rejected: header) {
            header = try await authorizationHeader()
            if closed { throw JMAPError.cancelled }
            request.setValue(header, forHTTPHeaderField: "Authorization")
            (lines, response) = try await transport.lines(for: request)
            if closed { throw JMAPError.cancelled }
        }
        if response.statusCode == 401 {
            if closed { throw JMAPError.cancelled }
            await reject()
            throw JMAPError.unauthorized
        }
        if (300..<400).contains(response.statusCode) { throw Self.offSite }
        guard (200..<300).contains(response.statusCode) else {
            throw JMAPError.http(status: response.statusCode, problem: nil)
        }
        let source = lines
        return AsyncThrowingStream { continuation in
            let task = Task {
                var parser = EventSourceParser()
                do {
                    for try await line in source {
                        guard let event = parser.feed(line), event.event == "state" else { continue }
                        if let change = try? JMAPCoding.decoder.decode(StateChange.self, from: Data(event.data.utf8)) {
                            continuation.yield(change)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Server-sent events from a path outside JMAP on the account's own
    /// server, such as Stalwart's `/api/live/…`. As with `fetch`, a 401
    /// here may mean no permission, so it does not end the session.
    /// `idleTimeout` is how long it may go without a byte.
    public func events(path: String, idleTimeout: TimeInterval) async throws
        -> AsyncThrowingStream<ServerSentEvent, Error>
    {
        guard let url = URL(string: path, relativeTo: sessionURL)?.absoluteURL, Origin.same(url, sessionURL) else {
            throw JMAPError.transport(String(localized: "地址不对：\(path)"))
        }
        if closed { throw JMAPError.cancelled }
        if rejected { throw JMAPError.unauthorized }
        var request = URLRequest(url: url)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.timeoutInterval = idleTimeout
        let header = try await authorizationHeader()
        if closed { throw JMAPError.cancelled }
        request.setValue(header, forHTTPHeaderField: "Authorization")
        let (lines, response) = try await transport.lines(for: request)
        if closed { throw JMAPError.cancelled }
        switch response.statusCode {
        case 200..<300: break
        case 300..<400: throw Self.offSite
        case 401: throw JMAPError.unauthorized
        default:
            // The error body is short JSON (a problem); read it for its detail.
            var body = ""
            for try await line in lines {
                body += line
                if body.count > 4096 { break }
            }
            let problem = try? JMAPCoding.decoder.decode(ProblemDetails.self, from: Data(body.utf8))
            throw JMAPError.http(status: response.statusCode, problem: problem)
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                var parser = EventSourceParser()
                do {
                    for try await line in lines {
                        if let event = parser.feed(line) { continuation.yield(event) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// GETs a path outside JMAP, such as Stalwart's `/api/schema`: on the
    /// account's server with its credentials, anywhere else (a schema
    /// redirected to a CDN) without. With `followRedirects: false` a 3xx is
    /// returned instead of followed. A 401 here (the management API) does
    /// not end the session: it may mean no permission, not bad credentials.
    public func fetch(path: String, followRedirects: Bool = true) async throws -> (Data, HTTPURLResponse) {
        guard let url = URL(string: path, relativeTo: sessionURL)?.absoluteURL else {
            throw JMAPError.transport(String(localized: "地址不对：\(path)"))
        }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard Origin.same(url, sessionURL) else {
            let (data, response) = try await send(request, followRedirects: followRedirects, repeatable: true)
            guard (200..<400).contains(response.statusCode) else {
                throw JMAPError.http(status: response.statusCode, problem: nil)
            }
            return (data, response)
        }
        return try await perform(request, followRedirects: followRedirects, endsSession: false)
    }

    private func perform(_ request: URLRequest) async throws -> Data {
        try await perform(request, followRedirects: true).0
    }

    static let offSite = JMAPError.transport(String(localized: "服务器把请求转去了别的网站，为了不把登录信息带过去，已经停下"))

    /// Sends a request with credentials, retrying once if the authenticator
    /// can recover from a 401. `safeToRepeat` (by default: a GET) means
    /// sending it twice does no harm, so a dropped connection is tried again.
    /// A final 401 rejects the credentials for good, unless `endsSession`
    /// is false.
    private func perform(
        _ original: URLRequest, followRedirects: Bool, safeToRepeat: Bool? = nil, endsSession: Bool = true
    ) async throws -> (Data, HTTPURLResponse) {
        // Closed on purpose: dropped, not a failure (it is not the
        // credentials, so nobody is asked to sign in again).
        if closed { throw JMAPError.cancelled }
        if rejected { throw JMAPError.unauthorized }
        if let url = original.url { try checkOrigin(url) }
        let repeatable = safeToRepeat ?? ((original.httpMethod ?? "GET") == "GET")
        var request = original
        var header = try await authorizationHeader()
        // Closed while this waited (a refresh, the network): not sent, and
        // its answer neither retried nor taken as the credentials failing.
        if closed { throw JMAPError.cancelled }
        request.setValue(header, forHTTPHeaderField: "Authorization")
        var (data, response) = try await send(request, followRedirects: followRedirects, repeatable: repeatable)
        // Closed while it was on its way: an answer the server gave is still
        // returned, as a draft it created must not be saved twice; only a
        // 401 is not acted on.
        // Only for requests whose 401 means the credentials: the management
        // API's may mean no permission, and refreshing a token for each
        // such page would rotate it for nothing.
        if response.statusCode == 401, endsSession, !closed, try await recover(rejected: header) {
            header = try await authorizationHeader()
            if closed { throw JMAPError.cancelled }
            request.setValue(header, forHTTPHeaderField: "Authorization")
            (data, response) = try await send(request, followRedirects: followRedirects, repeatable: repeatable)
        } else if response.statusCode == 401, !endsSession, !closed {
            // Not refreshed for it (above), but a token renewed by another
            // request while this one was on its way is tried once (#73).
            let renewed = try await authorizationHeader()
            if closed { throw JMAPError.cancelled }
            if renewed != header {
                header = renewed
                request.setValue(header, forHTTPHeaderField: "Authorization")
                (data, response) = try await send(request, followRedirects: followRedirects, repeatable: repeatable)
            }
        }
        switch response.statusCode {
        case 200..<300:
            return (data, response)
        case 300..<400 where !followRedirects:
            return (data, response)
        case 300..<400:
            // Followed unless it led to another site with the credentials.
            throw Self.offSite
        case 401:
            if closed { throw JMAPError.cancelled }
            if endsSession { await reject() }
            throw JMAPError.unauthorized
        default:
            let problem = try? JMAPCoding.decoder.decode(ProblemDetails.self, from: data)
            throw JMAPError.http(status: response.statusCode, problem: problem)
        }
    }

    private func send(
        _ request: URLRequest, followRedirects: Bool, repeatable: Bool
    ) async throws -> (Data, HTTPURLResponse) {
        var retries = 0
        while true {
            do {
                return try await transport.data(for: request, followRedirects: followRedirects)
            } catch let error as URLError where repeatable && retries < Self.retryDelays.count
                && Self.isDroppedConnection(error)
            {
                // Back from the background, iOS often still holds a
                // connection the network already dropped: the first request
                // on it fails although the server is fine.
                try await Task.sleep(for: Self.retryDelays[retries])
                if closed { throw JMAPError.cancelled }
                // Turned down while waiting: not again with the same credentials.
                if rejected { throw JMAPError.unauthorized }
                retries += 1
                continue
            } catch {
                throw Self.mapped(error)
            }
        }
    }

    static let retryDelays: [Duration] = [.milliseconds(300), .seconds(1)]

    /// Failures a moment later may not repeat: a stale connection, a
    /// network that is still coming back.
    static func isDroppedConnection(_ error: URLError) -> Bool {
        switch error.code {
        case .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost,
            .dnsLookupFailed:
            return true
        default:
            return false
        }
    }

    private static func mapped(_ error: Error) -> Error {
        switch error {
        case let error as URLError where error.code == .cancelled: return JMAPError.cancelled
        case let error as URLError: return JMAPError.transport(describe(error))
        default: return error
        }
    }

    public static func describe(_ error: URLError) -> String {
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost: return String(localized: "没有网络连接")
        case .cannotFindHost, .dnsLookupFailed: return String(localized: "找不到这台服务器")
        case .cannotConnectToHost: return String(localized: "连不上服务器")
        case .timedOut: return String(localized: "服务器没有响应")
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
            .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
            return String(localized: "服务器的 HTTPS 证书有问题")
        case .cancelled: return String(localized: "已取消")
        default: return error.localizedDescription
        }
    }
}
