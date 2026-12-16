import Foundation
import JMAP
import Security

/// How an account signs in. Secrets live in the keychain, not here.
public enum AuthMethod: Codable, Sendable, Hashable {
    /// HTTP Basic with the account password or an app password.
    case password
    /// OAuth with a dynamically registered client.
    case oauth(clientId: String, metadata: OAuthMetadataSnapshot)
}

/// The parts of the OAuth metadata an account keeps, so refreshing a token
/// does not need a discovery round trip first.
public struct OAuthMetadataSnapshot: Codable, Sendable, Hashable {
    public var issuer: String
    public var authorizationEndpoint: URL
    public var tokenEndpoint: URL
    public var revocationEndpoint: URL?

    public init(_ metadata: OAuthMetadata) {
        issuer = metadata.issuer
        authorizationEndpoint = metadata.authorizationEndpoint
        tokenEndpoint = metadata.tokenEndpoint
        revocationEndpoint = metadata.revocationEndpoint
    }

    public var metadata: OAuthMetadata {
        OAuthMetadata(
            issuer: issuer, authorizationEndpoint: authorizationEndpoint, tokenEndpoint: tokenEndpoint,
            registrationEndpoint: nil, revocationEndpoint: revocationEndpoint, deviceAuthorizationEndpoint: nil,
            codeChallengeMethodsSupported: ["S256"], scopesSupported: nil,
            authorizationResponseIssParameterSupported: true
        )
    }
}

public struct AccountConfig: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var email: String
    /// The name Basic auth uses; the address unless the user typed another.
    public var username: String
    public var displayName: String
    public var baseURL: URL
    public var sessionURL: URL
    public var auth: AuthMethod
    public var serverImplementation: String?

    public init(
        id: UUID = UUID(), email: String, username: String, displayName: String, baseURL: URL, sessionURL: URL,
        auth: AuthMethod, serverImplementation: String?
    ) {
        self.id = id
        self.email = email
        self.username = username
        self.displayName = displayName
        self.baseURL = baseURL
        self.sessionURL = sessionURL
        self.auth = auth
        self.serverImplementation = serverImplementation
    }

    /// The same account on the same server (signed in again, perhaps another
    /// way): same host and port, same account name.
    /// `https://host` and `https://host:443` are the same server.
    public func isSameAccount(as other: AccountConfig) -> Bool {
        sessionURL.scheme?.lowercased() == other.sessionURL.scheme?.lowercased()
            && sessionURL.host()?.lowercased() == other.sessionURL.host()?.lowercased()
            && Self.port(of: sessionURL) == Self.port(of: other.sessionURL)
            && displayName.caseInsensitiveCompare(other.displayName) == .orderedSame
    }

    private static func port(of url: URL) -> Int? {
        url.port ?? (url.scheme?.lowercased() == "https" ? 443 : url.scheme?.lowercased() == "http" ? 80 : nil)
    }
}

public enum Credential: Codable, Sendable, Equatable {
    case password(String)
    case oauth(OAuthTokens)
}

/// Where secrets go. The keychain in the app, memory in tests.
public protocol SecretStore: Sendable {
    func read(_ key: String) throws -> Data?
    func write(_ data: Data, for key: String) throws
    func delete(_ key: String) throws
}

public struct KeychainStore: SecretStore {
    public let service: String

    public init(service: String = "one.darker.keel") {
        self.service = service
    }

    private func query(_ key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
    }

    public func read(_ key: String) throws -> Data? {
        var query = query(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        return result as? Data
    }

    public func write(_ data: Data, for key: String) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            // Background refresh runs while the phone is locked.
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query(key) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query(key)
            item.merge(attributes) { _, new in new }
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw KeychainError(status: added) }
        } else if status != errSecSuccess {
            throw KeychainError(status: status)
        }
    }

    public func delete(_ key: String) throws {
        let status = SecItemDelete(query(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}

public struct KeychainError: Error, LocalizedError, Equatable {
    public let status: OSStatus
    public var errorDescription: String? { String(localized: "钥匙串出错（\(status)）") }
}

public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private var items: [String: Data] = [:]
    private let lock = NSLock()

    public init() {}

    public func read(_ key: String) throws -> Data? { lock.withLock { items[key] } }
    public func write(_ data: Data, for key: String) throws { lock.withLock { items[key] = data } }
    public func delete(_ key: String) throws { lock.withLock { items[key] = nil } }
}

/// The tokens an authenticator last wrote, to tell its own from a newer
/// sign-in's.
private final class Written: @unchecked Sendable {
    private let lock = NSLock()
    private var last: OAuthTokens

    init(_ tokens: OAuthTokens) { last = tokens }

    /// `write` gets the tokens last written and says whether it wrote.
    func replace(with fresh: OAuthTokens, _ write: (OAuthTokens) throws -> Bool) throws {
        try lock.withLock {
            if try write(last) { last = fresh }
        }
    }
}

/// The signed-in accounts (a JSON file) and their credentials (the secret store).
public final class AccountStore: @unchecked Sendable {
    private let fileURL: URL
    private let secrets: SecretStore
    /// Guards the list and the credentials together: a sign-out, a new
    /// sign-in and a token refresh each read and write both, and one landing
    /// between another's read and write could put back a removed token or
    /// write over a newer one (#73). Recursive: a refresh checks the list
    /// while holding it.
    private let lock = NSRecursiveLock()

    public init(directory: URL, secrets: SecretStore = KeychainStore()) {
        fileURL = directory.appending(path: "accounts.json")
        self.secrets = secrets
    }

    /// Application Support/Keel, left out of iCloud and computer backups:
    /// the mail cache and drafts are copies of what is on the server, and
    /// the credentials stay in this device's keychain anyway.
    public static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var directory = base.appending(path: "Keel", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directory.setResourceValues(values)
        return directory
    }

    public func accounts() -> [AccountConfig] {
        lock.withLock { (try? list()) ?? [] }
    }

    /// The list on disk: empty when there is none yet, an error when it is
    /// there but can't be read, so a save never writes over accounts it
    /// failed to read.
    private func list() throws -> [AccountConfig] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        return try JMAPCoding.decoder.decode([AccountConfig].self, from: Data(contentsOf: fileURL))
    }

    public func save(_ account: AccountConfig, credential: Credential) throws {
        try lock.withLock {
            var all = try list()
            try storeCredential(credential, for: account.id)
            all.removeAll { $0.id == account.id }
            all.append(account)
            try write(all)
        }
    }

    /// Off the list first, so a token refresh in flight no longer writes back;
    /// the credential goes even if the list cannot be written (a full disk),
    /// so a failed sign-out never leaves a working password behind.
    public func remove(_ id: UUID) throws {
        try lock.withLock {
            var listError: Error?
            do {
                var all = try list()
                all.removeAll { $0.id == id }
                try write(all)
            } catch {
                listError = error
            }
            try secrets.delete(id.uuidString)
            if let listError { throw listError }
        }
    }

    public func credential(for id: UUID) throws -> Credential? {
        try lock.withLock {
            guard let data = try secrets.read(id.uuidString) else { return nil }
            return try JMAPCoding.decoder.decode(Credential.self, from: data)
        }
    }

    public func storeCredential(_ credential: Credential, for id: UUID) throws {
        try lock.withLock {
            try secrets.write(JMAPCoding.encoder.encode(credential), for: id.uuidString)
        }
    }

    private func write(_ accounts: [AccountConfig]) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JMAPCoding.encoder.encode(accounts).write(to: fileURL, options: [.atomic])
    }

    /// The authenticator for an account's credential. OAuth refreshes are
    /// written back to the store before the new token is used.
    public func authenticator(for account: AccountConfig, oauth: OAuthClient = OAuthClient()) throws -> Authenticator {
        guard let credential = try credential(for: account.id) else { throw JMAPError.unauthorized }
        switch (account.auth, credential) {
        case (.password, .password(let password)):
            return BasicAuthenticator(username: account.username, password: password)
        case (.oauth(let clientId, let snapshot), .oauth(let tokens)):
            let id = account.id
            let written = Written(tokens)
            return OAuthAuthenticator(tokens: tokens, clientId: clientId, metadata: snapshot.metadata, client: oauth) {
                [weak self] fresh in
                guard let self else { return }
                // All under the store's lock: a sign-out or sign-in can't
                // land between the checks and the write.
                try self.lock.withLock {
                    // Signed out meanwhile: the tokens stay off the device.
                    guard self.accounts().contains(where: { $0.id == id }) else { return }
                    try written.replace(with: fresh) { last in
                        // Only over the grant this authenticator wrote last. Signed
                        // in again meanwhile (a newer grant, or a password), or
                        // signed out (nothing there): the keychain keeps it.
                        // Compared by token: dates lose their fraction of a
                        // second on the way into the keychain.
                        guard case .oauth(let stored)? = try self.credential(for: id),
                            stored.refreshToken == last.refreshToken, stored.accessToken == last.accessToken
                        else { return false }
                        try self.storeCredential(.oauth(fresh), for: id)
                        return true
                    }
                }
            }
        default:
            throw JMAPError.unauthorized
        }
    }
}
