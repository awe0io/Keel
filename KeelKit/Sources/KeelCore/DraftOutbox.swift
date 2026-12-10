import Foundation
import JMAP

/// A draft that has not reached the server yet.
public struct PendingDraft: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var message: OutgoingMessage
    /// The server draft this one replaces once it is saved.
    public var replacing: String?
    public var savedAt: Date

    public init(id: UUID = UUID(), message: OutgoingMessage, replacing: String?, savedAt: Date = Date()) {
        self.id = id
        self.message = message
        self.replacing = replacing
        self.savedAt = savedAt
    }
}

/// Drafts kept on the device until the server has them, so closing the
/// composer offline loses nothing. One small JSON file per account, written
/// before the call returns: it has to be on disk by the time the composer is
/// gone.
public final class DraftOutbox: @unchecked Sendable {
    private let fileURL: URL
    private let lock = NSLock()

    public init(directory: URL, accountId: UUID) {
        fileURL = directory.appending(path: "drafts-\(accountId.uuidString).json")
    }

    public func load() -> [PendingDraft] {
        lock.withLock {
            guard let data = try? Data(contentsOf: fileURL) else { return [] }
            return (try? JMAPCoding.decoder.decode([PendingDraft].self, from: data)) ?? []
        }
    }

    public func save(_ drafts: [PendingDraft]) throws {
        try lock.withLock {
            guard !drafts.isEmpty else {
                try? FileManager.default.removeItem(at: fileURL)
                return
            }
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JMAPCoding.encoder.encode(drafts)
            #if os(iOS)
                try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
                try data.write(to: fileURL, options: [.atomic])
            #endif
        }
    }
}
