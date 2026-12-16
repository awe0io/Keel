import Foundation
import JMAP

/// A mailbox as the sidebar shows it.
public struct MailboxNode: Sendable, Hashable, Identifiable {
    public var mailbox: Mailbox
    public var depth: Int
    public var title: String
    public var symbol: String

    public var id: String { mailbox.id }
    public var isSystem: Bool { mailbox.role != nil }
}

public enum MailboxTree {
    /// System mailboxes in the order Keel shows them.
    public static let roleOrder = ["inbox", "drafts", "sent", "archive", "junk", "trash"]

    public static func roleName(_ role: String) -> String? {
        switch role {
        case "inbox": return String(localized: "收件箱")
        case "drafts": return String(localized: "草稿")
        case "sent": return String(localized: "已发送")
        case "archive": return String(localized: "归档")
        case "junk": return String(localized: "垃圾邮件")
        case "trash": return String(localized: "废纸篓")
        case "all": return String(localized: "所有邮件")
        case "flagged": return String(localized: "旗标")
        case "important": return String(localized: "重要")
        default: return nil
        }
    }

    public static func symbol(for mailbox: Mailbox) -> String {
        switch mailbox.role {
        case "inbox": return "tray"
        case "drafts": return "doc"
        case "sent": return "paperplane"
        case "archive": return "archivebox"
        case "junk": return "xmark.bin"
        case "trash": return "trash"
        case "all": return "tray.2"
        case "flagged": return "flag"
        default: return "folder"
        }
    }

    /// System mailboxes show Chinese names; the server's own names ("Sent
    /// Items", "Deleted Items") are Stalwart defaults, not the user's choice.
    public static func title(for mailbox: Mailbox) -> String {
        if let role = mailbox.role, let name = roleName(role) { return name }
        return mailbox.name
    }

    /// System mailboxes first in `roleOrder`, then the user's own as a tree.
    public static func nodes(_ mailboxes: [Mailbox]) -> [MailboxNode] {
        let system = mailboxes.filter { $0.role != nil }.sorted { a, b in
            let ia = roleOrder.firstIndex(of: a.role ?? "") ?? roleOrder.count
            let ib = roleOrder.firstIndex(of: b.role ?? "") ?? roleOrder.count
            return ia != ib ? ia < ib : a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        var result = system.map { MailboxNode(mailbox: $0, depth: 0, title: title(for: $0), symbol: symbol(for: $0)) }

        // No id: nothing could open or hold it.
        let custom = mailboxes.filter { $0.role == nil && !$0.id.isEmpty }
        let customIds = Set(custom.map(\.id))
        let children = Dictionary(grouping: custom) { mailbox -> String in
            // Folders under a system mailbox or a missing parent start a tree.
            guard let parent = mailbox.parentId, customIds.contains(parent) else { return "" }
            return parent
        }
        func sorted(_ list: [Mailbox]) -> [Mailbox] {
            list.sorted { a, b in
                a.sortOrder != b.sortOrder
                    ? a.sortOrder < b.sortOrder : a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
        var placed = Set<String>()
        func place(_ mailbox: Mailbox, depth: Int) {
            // Each once: a server's loop of parents doesn't go round forever.
            guard placed.insert(mailbox.id).inserted else { return }
            result.append(MailboxNode(mailbox: mailbox, depth: depth, title: mailbox.name, symbol: "folder"))
            for child in sorted(children[mailbox.id] ?? []) { place(child, depth: depth + 1) }
        }
        for mailbox in sorted(children[""] ?? []) { place(mailbox, depth: 0) }
        // Folders in such a loop have no way up to the top: listed there.
        for mailbox in sorted(custom) where !placed.contains(mailbox.id) { place(mailbox, depth: 0) }
        return result
    }

    /// Mailboxes an email can be moved to from `current`.
    public static func moveTargets(_ mailboxes: [Mailbox], excluding current: String?) -> [MailboxNode] {
        nodes(mailboxes).filter { node in
            node.id != current && node.mailbox.role != "drafts" && node.mailbox.myRights?.mayAddItems != false
        }
    }
}
