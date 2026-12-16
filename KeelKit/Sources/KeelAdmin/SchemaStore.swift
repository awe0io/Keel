import Foundation
import JMAP

/// Fetches `/api/schema` and keeps it.
///
/// The server answers `/api/schema` with a 302 to `/api/schema/<hash>`,
/// whose body never changes (`cache-control: immutable`). The store asks
/// for the redirect only, and downloads the schema (about 1.2 MB) when it
/// has not seen that hash before. Decoded schemas stay in memory, shared by
/// every account on the same server version.
public actor AdminSchemaStore {
    public static let shared = AdminSchemaStore(
        directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: "AdminSchema", directoryHint: .isDirectory))

    private let directory: URL
    private var decoded: [String: AdminSchema] = [:]
    /// The same in Chinese, by the same key: translating 1.2 MB of schema
    /// is done once, here off the main actor, not on each open (#73).
    private var translated: [String: AdminSchema] = [:]

    public init(directory: URL) {
        self.directory = directory
    }

    public func schema(using client: JMAPClient) async throws -> AdminSchema {
        try await load(using: client).schema
    }

    /// The schema in the app's language: Chinese when the app shows in
    /// Chinese (`AdminText.chinese`), else the server's English.
    public func localizedSchema(using client: JMAPClient) async throws -> AdminSchema {
        let (schema, key) = try await load(using: client)
        guard AdminText.chinese else { return schema }
        if let key, let done = translated[key] { return done }
        let done = schema.inChinese()
        if let key { translated[key] = done }
        return done
    }

    /// The schema and the key it is kept under (nil when served directly).
    private func load(using client: JMAPClient) async throws -> (schema: AdminSchema, key: String?) {
        let (data, response) = try await client.fetch(path: "/api/schema", followRedirects: false)
        guard (300..<400).contains(response.statusCode),
            let location = response.value(forHTTPHeaderField: "Location")
        else {
            // Served directly: nothing to key a cache on.
            return (try decode(data), nil)
        }
        let key = Self.cacheKey(location, server: client.sessionURL)
        if let schema = decoded[key] { return (schema, key) }
        let file = directory.appending(path: "\(key).json")
        if let cached = try? Data(contentsOf: file), let schema = try? decode(cached) {
            decoded[key] = schema
            return (schema, key)
        }
        let (body, _) = try await client.fetch(path: location)
        let schema = try decode(body)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? body.write(to: file, options: .atomic)
        decoded[key] = schema
        return (schema, key)
    }

    /// The last path component, kept to safe characters, after the
    /// server's host: one server can't hand out a schema kept for another
    /// that happens to name the same hash (#73).
    static func cacheKey(_ location: String, server: URL? = nil) -> String {
        func safe(_ text: String) -> String {
            String(String.UnicodeScalarView(text.unicodeScalars.filter {
                CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
            }))
        }
        let last = safe(location.split(separator: "/").last.map(String.init) ?? location)
        let key = last.isEmpty ? "schema" : last
        guard let server, let host = server.host(), !host.isEmpty else { return key }
        let origin = safe(host.replacingOccurrences(of: ".", with: "-")) + (server.port.map { "-\($0)" } ?? "")
        return "\(origin)_\(key)"
    }

    private func decode(_ data: Data) throws -> AdminSchema {
        do {
            return try AdminSchema.decode(data)
        } catch {
            throw AdminError.badSchema("\(error)")
        }
    }
}
