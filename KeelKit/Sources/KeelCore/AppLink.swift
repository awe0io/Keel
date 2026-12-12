import Foundation

/// Where a link into the app goes: the widget's `keel://` links and the
/// home-screen quick actions, whose type is the same link.
public enum AppLink: Equatable, Sendable {
    case compose
    case search
    case newTempAddress
    /// The inbox of an account, or of the one on screen.
    case inbox(account: UUID?)
    case email(account: UUID, id: String)

    public static let scheme = "keel"

    /// The account it is for, if it names one.
    public var account: UUID? {
        switch self {
        case .inbox(let account): account
        case .email(let account, _): account
        case .compose, .search, .newTempAddress: nil
        }
    }

    public var url: URL {
        var parts = URLComponents()
        parts.scheme = Self.scheme
        switch self {
        case .compose: parts.host = "compose"
        case .search: parts.host = "search"
        case .newTempAddress: parts.host = "temp-mail"
        case .inbox(let account):
            parts.host = "inbox"
            if let account { parts.queryItems = [URLQueryItem(name: "account", value: account.uuidString)] }
        case .email(let account, let id):
            parts.host = "email"
            parts.queryItems = [
                URLQueryItem(name: "account", value: account.uuidString), URLQueryItem(name: "id", value: id),
            ]
        }
        return parts.url!
    }

    public init?(url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
            parts.scheme?.lowercased() == Self.scheme
        else { return nil }
        func value(_ name: String) -> String? {
            parts.queryItems?.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 }
        }
        let account = value("account").flatMap(UUID.init(uuidString:))
        switch parts.host?.lowercased() {
        case "compose": self = .compose
        case "search": self = .search
        case "temp-mail": self = .newTempAddress
        case "inbox": self = .inbox(account: account)
        case "email":
            guard let account, let id = value("id") else { return nil }
            self = .email(account: account, id: id)
        default: return nil
        }
    }

    public init?(string: String) {
        guard let url = URL(string: string) else { return nil }
        self.init(url: url)
    }
}
