import Foundation
import JMAP

public enum ReplyKind: Sendable {
    case reply, replyAll, forward
}

/// Builds replies and forwards from an email.
public enum ReplyComposer {
    public static func draft(
        _ kind: ReplyKind, to original: Email, from identity: Identity?, myAddresses: Set<String>,
        calendar: Calendar = .current, locale: Locale = Locale(identifier: "zh_Hans_CN")
    ) -> OutgoingMessage {
        let me = identity?.address ?? EmailAddress(email: myAddresses.first ?? "")
        let mine = Set(myAddresses.map { $0.lowercased() } + [me.email.lowercased()])
        var message = OutgoingMessage(identityId: identity?.id, from: me)
        let originalText = plainText(of: original)

        switch kind {
        case .reply, .replyAll:
            message.subject = replySubject(original.subject ?? "")
            let replyTo = original.replyTo?.isEmpty == false ? original.replyTo! : (original.from ?? [])
            var to = replyTo.filter { !mine.contains($0.email.lowercased()) }
            // Replying to my own sent message goes back to its recipients.
            if to.isEmpty { to = original.to ?? [] }
            message.to = unique(to)
            if kind == .replyAll {
                let toSet = Set(message.to.map { $0.email.lowercased() })
                message.cc = unique(
                    ((original.to ?? []) + (original.cc ?? [])).filter {
                        !mine.contains($0.email.lowercased()) && !toSet.contains($0.email.lowercased())
                    })
            }
            let messageIds = original.messageId ?? []
            message.inReplyTo = messageIds.isEmpty ? nil : messageIds
            let references = (original.references ?? []) + messageIds
            message.references = references.isEmpty ? nil : references
            message.replyingTo = original.id
            message.body = "\n\n" + attribution(original, calendar: calendar, locale: locale) + "\n"
                + quote(originalText)
        case .forward:
            message.subject = forwardSubject(original.subject ?? "")
            message.forwarding = original.id
            message.body = "\n\n" + forwardHeader(original, calendar: calendar, locale: locale) + "\n\n" + originalText
            message.attachments = forwardedAttachments(of: original)
        }
        return message
    }

    /// The files a forward carries: what the reader lists under the body,
    /// not the images an HTML body shows inline.
    public static func forwardedAttachments(of email: Email) -> [EmailBodyPart] {
        MessageRenderer.render(email, allowRemoteContent: false).attachments.filter { $0.blobId != nil }
    }

    /// A saved draft, back in the composer.
    public static func resume(_ draft: Email, identities: [Identity]) -> OutgoingMessage {
        let from = draft.from?.first ?? EmailAddress(email: "")
        let identity = identities.first { $0.email.caseInsensitiveCompare(from.email) == .orderedSame }
        return OutgoingMessage(
            identityId: identity?.id, from: from, to: draft.to ?? [], cc: draft.cc ?? [], bcc: draft.bcc ?? [],
            subject: draft.subject ?? "", body: plainText(of: draft), inReplyTo: draft.inReplyTo,
            references: draft.references, attachments: draft.attachments?.filter { $0.blobId != nil } ?? [])
    }

    public static func replySubject(_ subject: String) -> String {
        hasPrefix(subject, ["re:", "回复:", "回复：", "答复:", "答复："]) ? subject : "Re: \(subject)"
    }

    public static func forwardSubject(_ subject: String) -> String {
        hasPrefix(subject, ["fwd:", "fw:", "转发:", "转发："]) ? subject : "Fwd: \(subject)"
    }

    static func hasPrefix(_ subject: String, _ prefixes: [String]) -> Bool {
        let lower = subject.trimmingCharacters(in: .whitespaces).lowercased()
        return prefixes.contains { lower.hasPrefix($0) }
    }

    static func unique(_ addresses: [EmailAddress]) -> [EmailAddress] {
        var seen = Set<String>()
        return addresses.filter { !$0.email.isEmpty && seen.insert($0.email.lowercased()).inserted }
    }

    static func formatDate(_ date: Date, calendar: Calendar, locale: Locale) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate("yMMMdHHmm")
        return formatter.string(from: date)
    }

    static func attribution(_ email: Email, calendar: Calendar, locale: Locale) -> String {
        let name = email.from?.first?.displayName ?? "对方"
        return "\(formatDate(email.sentAt ?? email.receivedAt, calendar: calendar, locale: locale))，\(name) 写道："
    }

    static func forwardHeader(_ email: Email, calendar: Calendar, locale: Locale) -> String {
        func list(_ addresses: [EmailAddress]?) -> String {
            (addresses ?? []).map(AddressFormatter.full).joined(separator: ", ")
        }
        var lines = ["---------- 转发的邮件 ----------"]
        lines.append("发件人: \(list(email.from))")
        lines.append("日期: \(formatDate(email.sentAt ?? email.receivedAt, calendar: calendar, locale: locale))")
        lines.append("主题: \(email.subject ?? "")")
        lines.append("收件人: \(list(email.to))")
        if let cc = email.cc, !cc.isEmpty { lines.append("抄送: \(list(cc))") }
        return lines.joined(separator: "\n")
    }

    static func quote(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: "\n")
            .map { $0.isEmpty ? ">" : "> \($0)" }
            .joined(separator: "\n")
    }

    /// The email's text: its plain parts, or its HTML with the tags stripped.
    public static func plainText(of email: Email) -> String {
        let values = email.bodyValues ?? [:]
        let text = (email.textBody ?? []).compactMap { part -> String? in
            guard part.type.lowercased().hasPrefix("text/"), let id = part.partId else { return nil }
            let value = values[id]?.value
            return part.type.lowercased() == "text/html" ? value.map(stripTags) : value
        }
        if !text.isEmpty { return text.joined(separator: "\n") }
        let html = (email.htmlBody ?? []).compactMap { part -> String? in
            guard let id = part.partId, let value = values[id]?.value else { return nil }
            return part.type.lowercased() == "text/html" ? stripTags(value) : value
        }
        return html.isEmpty ? (email.preview ?? "") : html.joined(separator: "\n")
    }

    /// `<a href="url">label</a>` becomes `label <url>`, so a forward or a
    /// quote keeps where its links go. A link whose label is its address
    /// stays as it is; an image link becomes the address.
    static func keepLinkTargets(_ html: String) -> String {
        let pattern = #"<a\b[^>]*?\bhref\s*=\s*(["'])(.*?)\1[^>]*>([\s\S]*?)</a\s*>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return html }
        let source = html as NSString
        var result = ""
        var last = 0
        for match in regex.matches(in: html, range: NSRange(location: 0, length: source.length)) {
            result += source.substring(with: NSRange(location: last, length: match.range.location - last))
            let href = source.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
            let inner = source.substring(with: match.range(at: 3))
            let label = inner.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let target = href.lowercased().hasPrefix("mailto:") ? String(href.dropFirst(7)) : href
            if target.isEmpty || href.hasPrefix("#") || href.lowercased().hasPrefix("javascript:") {
                result += inner
            } else if label.isEmpty {
                result += target
            } else if label == target || label == href {
                result += inner
            } else {
                // Escaped, so the tag stripping that follows leaves it alone.
                result += inner + " &lt;" + target + "&gt;"
            }
            last = match.range.location + match.range.length
        }
        result += source.substring(from: last)
        return result
    }

    static func stripTags(_ html: String) -> String {
        var text = html.replacingOccurrences(
            of: "<(style|script|head)\\b[^>]*>[\\s\\S]*?</\\1\\s*>", with: "",
            options: [.regularExpression, .caseInsensitive])
        text = keepLinkTargets(text)
        text = text.replacingOccurrences(
            of: "<(br|/?p|/?div|/tr|/?h[1-6]|/?li)\\b[^>]*>", with: "\n",
            options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        // `&amp;` last, so `&amp;lt;` becomes `&lt;` and not `<`.
        let entities = [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")]
        for (entity, value) in entities { text = text.replacingOccurrences(of: entity, with: value) }
        text = text.replacingOccurrences(of: "\n[ \t]+", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public enum AddressFormatter {
    /// `Alice Chen <alice@example.org>`, or just the address.
    public static func full(_ address: EmailAddress) -> String {
        guard let name = address.name, !name.isEmpty, name != address.email else { return address.email }
        let needsQuotes = name.contains(where: { ",;<>\"@".contains($0) })
        return needsQuotes ? "\"\(name.replacingOccurrences(of: "\"", with: ""))\" <\(address.email)>" : "\(name) <\(address.email)>"
    }

    /// Parses what someone typed into a recipient field: addresses separated
    /// by commas, semicolons or new lines, each bare or as `Name <address>`.
    public static func parse(_ text: String) -> [EmailAddress] {
        var results: [EmailAddress] = []
        var current = ""
        var inQuotes = false
        var inAngle = false
        let separators: Set<Character> = [",", ";", "\n", "，", "；"]
        for character in text {
            if separators.contains(character) && !inQuotes && !inAngle {
                if let address = parseOne(current) { results.append(address) }
                current = ""
                continue
            }
            if character == "\"" { inQuotes.toggle() }
            if character == "<" { inAngle = true }
            if character == ">" { inAngle = false }
            current.append(character)
        }
        if let address = parseOne(current) { results.append(address) }
        return results
    }

    static func parseOne(_ raw: String) -> EmailAddress? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let open = text.lastIndex(of: "<"), let close = text.lastIndex(of: ">"), open < close {
            let email = text[text.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
            var name = text[..<open].trimmingCharacters(in: .whitespaces)
            name = name.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            return EmailAddress(name: name.isEmpty ? nil : name, email: email)
        }
        return EmailAddress(name: nil, email: text)
    }

    public static func isValid(_ email: String) -> Bool {
        email.range(of: "^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", options: .regularExpression) != nil
    }
}

/// Dates in the message list: 14:32, 昨天, 周三, 12月9日, 2025年12月9日.
public enum MailDateFormatter {
    public static func listString(
        for date: Date, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        if calendar.isDate(date, inSameDayAs: now) {
            formatter.setLocalizedDateFormatFromTemplate("jmm")
            return formatter.string(from: date)
        }
        let startOfToday = calendar.startOfDay(for: now)
        let startOfDate = calendar.startOfDay(for: date)
        let days = calendar.dateComponents([.day], from: startOfDate, to: startOfToday).day ?? 0
        if days == 1 { return String(localized: "昨天") }
        if days > 1 && days < 7 {
            formatter.setLocalizedDateFormatFromTemplate("EEE")
            return formatter.string(from: date)
        }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        formatter.setLocalizedDateFormatFromTemplate(sameYear ? "MMMd" : "yMMMd")
        return formatter.string(from: date)
    }

    /// Full date and time for the reader.
    public static func detailString(for date: Date, calendar: Calendar = .current, locale: Locale = .current)
        -> String
    {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: Date())
        formatter.setLocalizedDateFormatFromTemplate(sameYear ? "MMMdEEEjmm" : "yMMMdEEEjmm")
        return formatter.string(from: date)
    }

    /// 1.2 MB, 340 KB.
    public static func byteCount(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
