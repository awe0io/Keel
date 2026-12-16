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

    /// The file is there but couldn't be read (the device still locked,
    /// say): what is in it must not be written over with a shorter list.
    private var unreadable = false

    public func load() -> [PendingDraft] {
        lock.withLock { read() }
    }

    private func read() -> [PendingDraft] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            unreadable = false
            return []
        }
        guard let data = try? Data(contentsOf: fileURL) else {
            unreadable = true
            return []
        }
        unreadable = false
        do {
            return try JMAPCoding.decoder.decode([PendingDraft].self, from: data)
        } catch {
            // Damaged: moved aside, not written over, for a later version
            // (or a person) to get back (#73).
            let aside = fileURL.deletingPathExtension()
                .appendingPathExtension("damaged-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.moveItem(at: fileURL, to: aside)
            return []
        }
    }

    /// Signing out: the drafts go with the account, damaged copies too.
    public func clear() {
        lock.withLock {
            let manager = FileManager.default
            try? manager.removeItem(at: fileURL)
            let directory = fileURL.deletingLastPathComponent()
            let prefix = fileURL.deletingPathExtension().lastPathComponent + ".damaged-"
            for name in (try? manager.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasPrefix(prefix) {
                try? manager.removeItem(at: directory.appending(path: name))
            }
            unreadable = false
        }
    }

    /// Returns what it wrote: `drafts`, plus any it got back from a file it
    /// couldn't read before, for the caller to keep with its own.
    @discardableResult
    public func save(_ drafts: [PendingDraft]) throws -> [PendingDraft] {
        try lock.withLock {
            var drafts = drafts
            let recovering = unreadable
            if recovering {
                // Kept from the file it couldn't read: read it again, and
                // keep what is in it, or write nothing.
                let earlier = read()
                if unreadable { throw CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: fileURL.path]) }
                let ids = Set(drafts.map(\.id))
                drafts += earlier.filter { !ids.contains($0.id) }
            }
            guard !drafts.isEmpty else {
                try? FileManager.default.removeItem(at: fileURL)
                return []
            }
            do {
                try FileManager.default.createDirectory(
                    at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let data = try JMAPCoding.encoder.encode(drafts)
                #if os(iOS)
                    try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                #else
                    try data.write(to: fileURL, options: [.atomic])
                #endif
            } catch {
                // Not written: the old drafts are still only in the file,
                // so the next save has to merge them again.
                if recovering { unreadable = true }
                throw error
            }
            return drafts
        }
    }
}
