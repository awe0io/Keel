import JMAP

/// Threads taken out of a list on this device (moved, archived, marked as
/// junk) that a list read from the server must not bring back: one read
/// before the server had the move, or still under way when it did.
///
/// Every read of a list gets a number when it starts. A hold lasts while
/// the move is under way, then covers only the reads started before it was
/// done; the first read started after that shows what the server has.
public struct RowHolds: Sendable {
    /// Mailbox → thread → the last read the hold covers.
    private var holds: [String: [String: Int]] = [:]
    private var reads = 0
    /// Reads started and not yet ended: a hold one of them still needs stays.
    private var active: Set<Int> = []

    public init() {}

    /// A read of a list starts; its number.
    public mutating func beginRead() -> Int {
        reads += 1
        active.insert(reads)
        return reads
    }

    /// The read is done (answered, failed or dropped).
    public mutating func endRead(_ read: Int) {
        active.remove(read)
    }

    /// The thread is on its way out of the mailbox.
    public mutating func hold(_ threadId: String, in mailboxId: String) {
        holds[mailboxId, default: [:]][threadId] = .max
    }

    /// The server has the move: reads started from now on are up to date.
    public mutating func settle(_ threadId: String, in mailboxId: String) {
        guard holds[mailboxId]?[threadId] != nil else { return }
        holds[mailboxId]?[threadId] = reads
    }

    /// The move failed or was undone: the thread belongs in the list again.
    public mutating func release(_ threadId: String, in mailboxId: String) {
        holds[mailboxId]?[threadId] = nil
        if holds[mailboxId]?.isEmpty == true { holds[mailboxId] = nil }
    }

    public func isHeld(_ threadId: String, in mailboxId: String, read: Int) -> Bool {
        guard let last = holds[mailboxId]?[threadId] else { return false }
        return read <= last
    }

    /// What read `read` of a mailbox found, without the threads held out of
    /// it, leaving the holds as they are: for reads that run beside the
    /// list's own (a filter's), which must not end a hold one of those
    /// still needs.
    public func filter(_ page: EmailPage, in mailboxId: String, read: Int) -> EmailPage {
        guard let held = holds[mailboxId] else { return page }
        var page = page
        let before = page.emails.count
        page.emails.removeAll { held[$0.threadId].map { read <= $0 } ?? false }
        let removed = before - page.emails.count
        if removed > 0 { page.total = page.total.map { max(0, $0 - removed) } }
        return page
    }

    /// What read `read` of a mailbox found, without the threads held out of
    /// it. A hold this read is newer than is done with, unless another read
    /// still under way (a filter's, say) is older and needs it.
    public mutating func finish(_ page: EmailPage, in mailboxId: String, read: Int) -> EmailPage {
        var page = page
        if let held = holds[mailboxId] {
            let before = page.emails.count
            page.emails.removeAll { held[$0.threadId].map { read <= $0 } ?? false }
            let removed = before - page.emails.count
            if removed > 0 { page.total = page.total.map { max(0, $0 - removed) } }
            holds[mailboxId] = held.filter { hold in
                hold.value >= read || active.contains { $0 != read && $0 <= hold.value }
            }
            if holds[mailboxId]?.isEmpty == true { holds[mailboxId] = nil }
        }
        return page
    }
}
