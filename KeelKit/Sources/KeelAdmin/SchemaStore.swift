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

    public init(directory: URL) {
        self.directory = directory
    }

    public func schema(using client: JMAPClient) async throws -> AdminSchema {
        let (data, response) = try await client.fetch(path: "/api/schema", followRedirects: false)
        guard (300..<400).contains(response.statusCode),
            let location = response.value(forHTTPHeaderField: "Location")
        else {
            // Served directly: nothing to key a cache on.
            return try decode(data)
        }
        let key = Self.cacheKey(location)
        if let schema = decoded[key] { return schema }
        let file = directory.appending(path: "\(key).json")
        if let cached = try? Data(contentsOf: file), let schema = try? decode(cached) {
            decoded[key] = schema
            return schema
        }
        let (body, _) = try await client.fetch(path: location)
        let schema = try decode(body)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? body.write(to: file, options: .atomic)
        decoded[key] = schema
        return schema
    }

    /// The last path component, kept to safe characters.
    static func cacheKey(_ location: String) -> String {
        let last = location.split(separator: "/").last.map(String.init) ?? location
        let safe = last.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }
        let key = String(String.UnicodeScalarView(safe))
        return key.isEmpty ? "schema" : key
    }

    private func decode(_ data: Data) throws -> AdminSchema {
        do {
            return try AdminSchema.decode(data)
        } catch {
            throw AdminError.badSchema("\(error)")
        }
    }
}
