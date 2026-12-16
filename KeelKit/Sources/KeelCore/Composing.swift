import Foundation
import JMAP

public enum ReplyKind: Sendable {
    case reply, replyAll, forward
}

/// Builds replies and forwards from an email.
public enum ReplyComposer {
    /// `hidden`: the account's hidden addresses. A reply to mail sent to one
    /// goes out from it, so the real address stays out of the reply.
    public static func draft(
        _ kind: ReplyKind, to original: Email, from identity: Identity?, myAddresses: Set<String>,
        hidden: Set<String> = [], calendar: Calendar = .current, locale: Locale = Locale(identifier: "zh_Hans_CN")
    ) -> OutgoingMessage {
        let hidden = Set(hidden.map { $0.lowercased() })
        // Without an identity: one of my own addresses, never a hidden one
        // picked at random from the set.
        var me = identity?.address
            ?? EmailAddress(email: myAddresses.map { $0.lowercased() }.filter { !hidden.contains($0) }.sorted().first ?? "")
        // Mail to a hidden address, or my own mail sent from one (following
        // up on my reply): the reply goes out from it.
        let involved = (original.to ?? []) + (original.cc ?? []) + (original.bcc ?? []) + (original.from ?? [])
        if kind != .forward, let alias = involved.first(where: { hidden.contains($0.email.lowercased()) }) {
            // No name either: the name could give the person away too.
            me = EmailAddress(email: alias.email)
        }
        let mine = Set(myAddresses.map { $0.lowercased() } + hidden + [me.email.lowercased()])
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
        var message = OutgoingMessage(
            identityId: identity?.id, from: from, to: draft.to ?? [], cc: draft.cc ?? [], bcc: draft.bcc ?? [],
            subject: draft.subject ?? "", body: plainText(of: draft), inReplyTo: draft.inReplyTo,
            references: draft.references, attachments: draft.attachments?.filter { $0.blobId != nil } ?? [])
        // Kept, so sending it looks in Sent first: a try whose answer got
        // lost may have left this copy behind.
        message.messageId = draft.messageId?.first
        if let html = html(of: draft) {
            message.originalHTML = html
            message.originalText = message.body
            // Images the HTML shows that sit in its body rather than among
            // the files: carried along, inline, so they still show.
            let carried = Set(message.attachments.compactMap(\.blobId))
            for part in draft.htmlBody ?? [] where part.isImage && part.blobId != nil && part.cid != nil {
                guard !carried.contains(part.blobId!) else { continue }
                var inline = part
                inline.disposition = "inline"
                message.attachments.append(inline)
                message.htmlImages.insert(part.blobId!)
            }
        }
        return message
    }

    /// The HTML body of an email, if it has one. Plain-text segments
    /// among its HTML ones (an appendix) stay, in order, as HTML, as the
    /// reader shows them.
    static func html(of email: Email) -> String? {
        let values = email.bodyValues ?? [:]
        let parts = email.htmlBody ?? []
        guard parts.contains(where: { $0.type.lowercased() == "text/html" }) else { return nil }
        let fragments = parts.compactMap { part -> String? in
            let type = part.type.lowercased()
            guard type.hasPrefix("text/"), let id = part.partId, let value = values[id]?.value else { return nil }
            return type == "text/html" ? value : MessageRenderer.plainTextToHTML(value)
        }
        return fragments.isEmpty ? nil : fragments.joined(separator: "\n")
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
        let name = email.from?.first?.displayName ?? String(localized: "对方")
        return String(localized: "\(formatDate(email.sentAt ?? email.receivedAt, calendar: calendar, locale: locale))，\(name) 写道：")
    }

    static func forwardHeader(_ email: Email, calendar: Calendar, locale: Locale) -> String {
        func list(_ addresses: [EmailAddress]?) -> String {
            (addresses ?? []).map(AddressFormatter.full).joined(separator: ", ")
        }
        var lines = [String(localized: "---------- 转发的邮件 ----------")]
        lines.append(String(localized: "发件人: \(list(email.from))"))
        lines.append(String(localized: "日期: \(formatDate(email.sentAt ?? email.receivedAt, calendar: calendar, locale: locale))"))
        lines.append(String(localized: "主题: \(email.subject ?? "")"))
        lines.append(String(localized: "收件人: \(list(email.to))"))
        if let cc = email.cc, !cc.isEmpty { lines.append(String(localized: "抄送: \(list(cc))")) }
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

    /// The text of the email's HTML parts alone, tags stripped; empty when
    /// it has none. For a code the plain part leaves out ("open the HTML").
    public static func htmlText(of email: Email) -> String {
        let values = email.bodyValues ?? [:]
        return (email.htmlBody ?? []).compactMap { part -> String? in
            guard part.type.lowercased() == "text/html", let id = part.partId, let value = values[id]?.value else {
                return nil
            }
            return stripTags(value)
        }
        .joined(separator: "\n")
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

    /// An HTML body's text, for showing it where only text is edited.
    public static func htmlText(_ html: String) -> String { stripTags(html) }

    static func stripTags(_ html: String) -> String {
        var text = html.replacingOccurrences(
            of: "<(style|script|head)\\b[^>]*>[\\s\\S]*?</\\1\\s*>", with: "",
            options: [.regularExpression, .caseInsensitive])
        text = keepLinkTargets(text)
        text = text.replacingOccurrences(
            of: "<(br|/?p|/?div|/tr|/?h[1-6]|/?li)\\b[^>]*>", with: "\n",
            options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        text = decodeEntities(text)
        text = text.replacingOccurrences(of: "\n[ \t]+", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension ReplyComposer {
    /// Character references in one pass: decimal, hex and the named ones mail
    /// uses. One pass, so `&amp;lt;` becomes `&lt;` and not `<`. Names not
    /// in the table stay as written.
    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&"),
            let regex = try? NSRegularExpression(pattern: "&(#[0-9]{1,8}|#[xX][0-9a-fA-F]{1,7}|[a-zA-Z][a-zA-Z0-9]{1,31});")
        else { return text }
        let source = text as NSString
        var result = ""
        var last = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            result += source.substring(with: NSRange(location: last, length: match.range.location - last))
            let name = source.substring(with: match.range(at: 1))
            if let value = entityValue(name) {
                result += value
            } else {
                result += source.substring(with: match.range)
            }
            last = match.range.location + match.range.length
        }
        result += source.substring(from: last)
        return result
    }

    static func entityValue(_ name: String) -> String? {
        if name.hasPrefix("#") {
            let digits = name.dropFirst()
            let code: UInt32?
            if digits.first == "x" || digits.first == "X" {
                code = UInt32(digits.dropFirst(), radix: 16)
            } else {
                code = UInt32(digits)
            }
            guard let code else { return nil }
            // NUL, surrogates and past the last code point: the replacement character.
            guard code != 0, let scalar = Unicode.Scalar(code) else { return "\u{FFFD}" }
            return String(Character(scalar))
        }
        return namedEntities[name]
    }

    static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
        "ensp": " ", "emsp": " ", "thinsp": " ", "shy": "", "zwnj": "\u{200C}", "zwj": "\u{200D}",
        "lrm": "\u{200E}", "rlm": "\u{200F}",
        "ndash": "–", "mdash": "—", "hellip": "…", "bull": "•", "middot": "·",
        "lsquo": "‘", "rsquo": "’", "sbquo": "‚", "ldquo": "“", "rdquo": "”", "bdquo": "„",
        "laquo": "«", "raquo": "»", "lsaquo": "‹", "rsaquo": "›",
        "euro": "€", "cent": "¢", "pound": "£", "yen": "¥", "curren": "¤",
        "copy": "©", "reg": "®", "trade": "™", "sect": "§", "para": "¶", "deg": "°",
        "plusmn": "±", "times": "×", "divide": "÷", "micro": "µ", "permil": "‰",
        "frac14": "¼", "frac12": "½", "frac34": "¾", "sup1": "¹", "sup2": "²", "sup3": "³",
        "iexcl": "¡", "iquest": "¿", "dagger": "†", "Dagger": "‡", "prime": "′", "Prime": "″",
        "larr": "←", "rarr": "→", "uarr": "↑", "darr": "↓", "harr": "↔",
        "hearts": "♥", "check": "✓", "minus": "−", "le": "≤", "ge": "≥", "ne": "≠", "asymp": "≈",
        "infin": "∞", "ordf": "ª", "ordm": "º", "macr": "¯", "acute": "´", "uml": "¨", "cedil": "¸",
        "Agrave": "À", "Aacute": "Á", "Acirc": "Â", "Atilde": "Ã", "Auml": "Ä", "Aring": "Å", "AElig": "Æ",
        "Ccedil": "Ç", "Egrave": "È", "Eacute": "É", "Ecirc": "Ê", "Euml": "Ë",
        "Igrave": "Ì", "Iacute": "Í", "Icirc": "Î", "Iuml": "Ï", "ETH": "Ð", "Ntilde": "Ñ",
        "Ograve": "Ò", "Oacute": "Ó", "Ocirc": "Ô", "Otilde": "Õ", "Ouml": "Ö", "Oslash": "Ø",
        "Ugrave": "Ù", "Uacute": "Ú", "Ucirc": "Û", "Uuml": "Ü", "Yacute": "Ý", "THORN": "Þ", "szlig": "ß",
        "agrave": "à", "aacute": "á", "acirc": "â", "atilde": "ã", "auml": "ä", "aring": "å", "aelig": "æ",
        "ccedil": "ç", "egrave": "è", "eacute": "é", "ecirc": "ê", "euml": "ë",
        "igrave": "ì", "iacute": "í", "icirc": "î", "iuml": "ï", "eth": "ð", "ntilde": "ñ",
        "ograve": "ò", "oacute": "ó", "ocirc": "ô", "otilde": "õ", "ouml": "ö", "oslash": "ø",
        "ugrave": "ù", "uacute": "ú", "ucirc": "û", "uuml": "ü", "yacute": "ý", "thorn": "þ", "yuml": "ÿ",
        "OElig": "Œ", "oelig": "œ", "Scaron": "Š", "scaron": "š", "Yuml": "Ÿ",
    ]
}

public enum AddressFormatter {
    /// `Alice Chen <alice@example.org>`, or just the address.
    public static func full(_ address: EmailAddress) -> String {
        guard let name = address.name, !name.isEmpty, name != address.email else { return address.email }
        // Quoted when it holds what `parse` splits on, the full-width
        // comma and semicolon of a Chinese name too (#73).
        let needsQuotes = name.contains(where: { ",;<>\"@，；\n".contains($0) })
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
