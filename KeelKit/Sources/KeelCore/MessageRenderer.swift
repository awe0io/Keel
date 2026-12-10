import Foundation
import JMAP

/// An email body turned into one safe HTML document for the reader.
public struct RenderedMessage: Sendable, Equatable {
    public var html: String
    /// The body refers to images or styles on other servers.
    public var hasRemoteContent: Bool
    /// The email sets its own colors, so it stays light in dark mode.
    public var usesOwnColors: Bool
    /// Attachments to list under the body (inline images excluded).
    public var attachments: [EmailBodyPart]
}

/// Builds the reader's HTML. Nothing in it can run script or reach the
/// network unless the user allows remote content: JavaScript is off in the
/// web view, and a Content-Security-Policy limits loads to `keel-blob:`
/// (the email's own parts, served by the app) and `data:`.
public enum MessageRenderer {
    /// Scheme the web view serves an email's parts under:
    /// `keel-blob://<blobId>?type=image/png&name=logo.png`.
    public static let blobScheme = "keel-blob"

    public static func render(_ email: Email, allowRemoteContent: Bool) -> RenderedMessage {
        let parts = (email.htmlBody?.isEmpty == false ? email.htmlBody : email.textBody) ?? []
        var fragments: [String] = []
        var inlinePartIds = Set<String>()
        for part in parts {
            let type = part.type.lowercased()
            if type == "text/html", let value = bodyValue(email, part) {
                fragments.append(sanitize(value))
            } else if type.hasPrefix("text/"), let value = bodyValue(email, part) {
                fragments.append(plainTextToHTML(value))
            } else if part.isImage, let blobId = part.blobId {
                if let partId = part.partId { inlinePartIds.insert(partId) }
                fragments.append("<img src=\"\(blobURL(blobId: blobId, type: part.type, name: part.name))\">")
            }
        }
        if fragments.isEmpty, let preview = email.preview {
            fragments.append(plainTextToHTML(preview))
        }
        var content = fragments.joined(separator: "\n")

        // cid: references point at the email's own parts.
        var referencedCids = Set<String>()
        for part in email.attachments ?? [] {
            guard let cid = part.cid, let blobId = part.blobId else { continue }
            let url = blobURL(blobId: blobId, type: part.type, name: part.name)
            for variant in ["cid:\(cid)", "CID:\(cid)", "cid:<\(cid)>"] where content.contains(variant) {
                content = content.replacingOccurrences(of: variant, with: url)
                referencedCids.insert(cid)
            }
        }

        let attachments = (email.attachments ?? []).filter { part in
            if let cid = part.cid, referencedCids.contains(cid) { return false }
            if let partId = part.partId, inlinePartIds.contains(partId) { return false }
            return true
        }

        let hasRemote = containsRemoteContent(content)
        let ownColors = specifiesColors(content)
        return RenderedMessage(
            html: document(body: content, allowRemote: allowRemoteContent, ownColors: ownColors),
            hasRemoteContent: hasRemote,
            usesOwnColors: ownColors,
            attachments: attachments
        )
    }

    static func bodyValue(_ email: Email, _ part: EmailBodyPart) -> String? {
        guard let partId = part.partId else { return nil }
        return email.bodyValues?[partId]?.value
    }

    public static func blobURL(blobId: String, type: String, name: String?) -> String {
        var components = URLComponents()
        components.scheme = blobScheme
        // Blob ids go in the path: they are longer than a host label may be,
        // and hosts get lowercased.
        components.host = "blob"
        components.path = "/" + blobId
        components.queryItems = [URLQueryItem(name: "type", value: type)]
            + (name.map { [URLQueryItem(name: "name", value: $0)] } ?? [])
        return components.string ?? "\(blobScheme)://blob/\(blobId)"
    }

    /// The blob a `keel-blob:` URL names.
    public static func blobReference(from url: URL) -> (blobId: String, type: String, name: String)? {
        guard url.scheme == blobScheme,
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        let blobId = String(components.path.drop(while: { $0 == "/" }))
        guard !blobId.isEmpty else { return nil }
        let items = components.queryItems ?? []
        let type = items.first(where: { $0.name == "type" })?.value ?? "application/octet-stream"
        let name = items.first(where: { $0.name == "name" })?.value ?? "file"
        return (blobId, type, name)
    }

    // MARK: Sanitizing

    /// Strips what has no business in a mail body. Script cannot run anyway
    /// (JavaScript is off and the CSP has no script-src); this keeps the
    /// document tidy and stops refreshes and frames.
    static func sanitize(_ html: String) -> String {
        var result = html
        let patterns = [
            "<script\\b[^>]*>[\\s\\S]*?</script\\s*>",
            "<script\\b[^>]*/?>",
            "<(iframe|frame|frameset|object|embed|applet)\\b[^>]*>[\\s\\S]*?</\\1\\s*>",
            "<(iframe|frame|frameset|object|embed|applet|base)\\b[^>]*/?>",
            "<meta\\b[^>]*http-equiv\\s*=\\s*[\"']?(refresh|content-security-policy|set-cookie)[^>]*>",
            "\\son[a-z]+\\s*=\\s*(\"[^\"]*\"|'[^']*'|[^\\s>]+)",
        ]
        for pattern in patterns {
            result = result.replacingOccurrences(
                of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
        }
        result = result.replacingOccurrences(
            of: "(href|src)\\s*=\\s*([\"']?)\\s*javascript:", with: "$1=$2about:blank#",
            options: [.regularExpression, .caseInsensitive])
        return result
    }

    static func containsRemoteContent(_ html: String) -> Bool {
        let patterns = [
            "(src|background|poster)\\s*=\\s*[\"']?\\s*(https?:)?//",
            // Any candidate in a srcset list (img, picture > source).
            "srcset\\s*=\\s*[\"']?(?:[^\"'>]*,)?\\s*(https?:)?//",
            "url\\(\\s*[\"']?\\s*(https?:)?//",
            "<link\\b[^>]*href\\s*=\\s*[\"']?\\s*(https?:)?//",
            "@import",
        ]
        return patterns.contains { html.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    static func specifiesColors(_ html: String) -> Bool {
        let patterns = ["bgcolor\\s*=", "background(-color)?\\s*:", "[^-]color\\s*:", "<font\\b[^>]*color\\s*="]
        return patterns.contains { html.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    // MARK: Plain text

    public static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// Plain text with quotes as blockquotes and links made clickable.
    static func plainTextToHTML(_ text: String) -> String {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var html = ""
        var quoteDepth = 0
        var buffer: [String] = []

        func flush() {
            guard !buffer.isEmpty else { return }
            html += linkify(escape(buffer.joined(separator: "\n")))
            buffer.removeAll()
        }

        for line in normalized.components(separatedBy: "\n") {
            var depth = 0
            var rest = Substring(line)
            while rest.hasPrefix(">") {
                depth += 1
                rest = rest.dropFirst()
                if rest.hasPrefix(" ") { rest = rest.dropFirst() }
            }
            if depth != quoteDepth {
                flush()
                if depth > quoteDepth {
                    html += String(repeating: "<blockquote class=\"keel-quote\">", count: depth - quoteDepth)
                } else {
                    html += String(repeating: "</blockquote>", count: quoteDepth - depth)
                }
                quoteDepth = depth
            }
            buffer.append(String(rest))
        }
        flush()
        html += String(repeating: "</blockquote>", count: quoteDepth)
        return "<div class=\"keel-plain\">\(html)</div>"
    }

    static func linkify(_ escaped: String) -> String {
        let urlPattern = "\\bhttps?://[^\\s<>\"]+[^\\s<>\".,;:!?)\\]'。，；：！？）】]"
        var result = escaped.replacingOccurrences(
            of: urlPattern, with: "<a href=\"$0\">$0</a>", options: .regularExpression)
        let mailPattern = "(?<![\\w./:@-])([A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,})(?![^<]*</a>)"
        result = result.replacingOccurrences(
            of: mailPattern, with: "<a href=\"mailto:$1\">$1</a>", options: .regularExpression)
        return result
    }

    // MARK: Document

    static func document(body: String, allowRemote: Bool, ownColors: Bool) -> String {
        let remote = allowRemote ? " https: http:" : ""
        let csp = [
            "default-src 'none'",
            "img-src \(blobScheme): data:\(remote)",
            "style-src 'unsafe-inline'\(remote)",
            "font-src data:\(remote)",
            "media-src 'none'",
            "form-action 'none'",
            "base-uri 'none'",
        ].joined(separator: "; ")
        let colorScheme = ownColors ? "light" : "light dark"
        let darkStyle =
            ownColors
            ? "body { background: #FFFFFF; color: #0B0B0B; }"
            : """
            @media (prefers-color-scheme: dark) {
              body { color: #E4E4E4; }
              a { color: #0A84FF; }
              .keel-quote { border-color: #38383A; color: #A5A5A5; }
            }
            """
        return """
            <!doctype html>
            <html>
            <head>
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <meta http-equiv="Content-Security-Policy" content="\(csp)">
            <meta name="color-scheme" content="\(colorScheme)">
            <style>
            html, body { margin: 0; padding: 0; background: transparent; }
            body {
              font: -apple-system-body;
              font-family: -apple-system, "PingFang SC", sans-serif;
              color: #0B0B0B;
              line-height: 1.45;
              overflow-wrap: anywhere;
              -webkit-text-size-adjust: 100%;
            }
            .keel-root { padding: 12px 16px 24px; }
            img { max-width: 100%; height: auto; }
            table { max-width: 100%; }
            pre, code { white-space: pre-wrap; }
            a { color: #007AFF; }
            .keel-plain { white-space: pre-wrap; }
            .keel-quote { margin: 8px 0; padding-left: 12px; border-left: 3px solid #E7E7E8; color: #535353; }
            \(darkStyle)
            </style>
            </head>
            <body><div class="keel-root">\(body)</div></body>
            </html>
            """
    }
}
