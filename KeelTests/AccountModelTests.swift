import Foundation
import JMAP
import KeelCore
import Testing

@testable import Keel

/// The app's own state layer, which `swift test` on KeelKit cannot reach
/// (#38). Runs inside the app on the simulator, without a server: what an
/// account does before and without a connection.
@MainActor
@Suite("Account model")
struct AccountModelTests {
    func config(id: UUID = UUID()) -> AccountConfig {
        AccountConfig(
            id: id, email: "lin@keel.test", username: "lin@keel.test", displayName: "Lin",
            baseURL: URL(string: "http://127.0.0.1:9")!, sessionURL: URL(string: "http://127.0.0.1:9/jmap/session")!,
            auth: .password, serverImplementation: nil)
    }

    /// Only the account list goes here; the model keeps drafts and the
    /// cache in the app's own folder, under the account's (fresh) id.
    func store() -> AccountStore {
        AccountStore(directory: FileManager.default.temporaryDirectory.appending(path: "keel-tests-\(UUID().uuidString)"))
    }

    func message(_ body: String) -> OutgoingMessage {
        OutgoingMessage(
            from: EmailAddress(email: "lin@keel.test"), to: [EmailAddress(email: "zhou@keel.test")], subject: "草稿",
            body: body)
    }

    /// Offline, a draft stays on the device, survives the app being closed
    /// (a new model for the same account reads it back), and says so.
    @Test func anOfflineDraftIsKeptOnTheDevice() async throws {
        let id = UUID()
        let account = AccountModel(config: config(id: id), store: store())
        defer {
            // Closed first: a flush the model queued finds it closed.
            account.stop()
            account.outbox.clear()
        }
        let pending = UUID()
        account.keepDraft(message("写到一半"), replacing: "server-draft", pending: pending, announce: false)
        #expect(account.pendingDrafts.map(\.id) == [pending])
        #expect(account.pendingDrafts.first?.replacing == "server-draft")
        // Nothing uploaded it: the composer still replaces the draft it opened.
        #expect(account.serverDraftId("server-draft", pending: pending) == "server-draft")

        await account.flushDrafts(announce: true)
        #expect(account.toast?.kind == .info)
        #expect(account.pendingDrafts.count == 1)

        let reopened = AccountModel(config: config(id: id), store: store())
        #expect(reopened.pendingDrafts.map(\.id) == [pending])
        #expect(reopened.pendingDrafts.first?.message.body == "写到一半")
    }

    /// Kept again from the same composer: one copy, the newest.
    @Test func keepingAgainReplacesTheDeviceCopy() {
        let account = AccountModel(config: config(), store: store())
        defer {
            // Closed first: a flush the model queued finds it closed.
            account.stop()
            account.outbox.clear()
        }
        let pending = UUID()
        account.keepDraft(message("一"), replacing: nil, pending: pending, announce: false)
        account.keepDraft(message("一二"), replacing: nil, pending: pending, announce: false)
        #expect(account.pendingDrafts.count == 1)
        #expect(account.pendingDrafts.first?.message.body == "一二")
    }

    /// Sent or emptied: the device copy goes, also from disk.
    @Test func aDiscardedDraftIsGoneForGood() {
        let id = UUID()
        let account = AccountModel(config: config(id: id), store: store())
        defer {
            // Closed first: a flush the model queued finds it closed.
            account.stop()
            account.outbox.clear()
        }
        let pending = UUID()
        account.keepDraft(message("不要了"), replacing: nil, pending: pending, announce: false)
        account.discardPendingDraft(pending)
        #expect(account.pendingDrafts.isEmpty)
        #expect(AccountModel(config: config(id: id), store: store()).pendingDrafts.isEmpty)
    }
}

@Suite("Notification watermark")
struct WatermarkTests {
    func email(_ id: String, at seconds: TimeInterval) -> Email {
        Email(id: id, threadId: "t-\(id)", mailboxIds: ["inbox": true], receivedAt: Date(timeIntervalSince1970: seconds))
    }

    @Test func theNewestSecondAndWhatWasSeenInIt() throws {
        let mark = try #require(AccountModel.Watermark([email("a", at: 100), email("b", at: 200), email("c", at: 200)]))
        #expect(mark.date == Date(timeIntervalSince1970: 200))
        #expect(mark.ids == ["b", "c"])
        // Another message in that same second is still new; older ones are not.
        #expect(mark.isNew(email("d", at: 200)))
        #expect(!mark.isNew(email("b", at: 200)))
        #expect(!mark.isNew(email("e", at: 150)))
        #expect(mark.isNew(email("f", at: 201)))
        #expect(AccountModel.Watermark([]) == nil)
    }
}
