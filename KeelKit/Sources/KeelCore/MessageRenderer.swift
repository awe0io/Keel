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
    /// The blobs the document may load, by id: this email's own parts. The
    /// type and name to serve each with come from here, never from the URL.
    public var blobs: [String: BlobFile] = [:]
}

public struct BlobFile: Sendable, Equatable {
    public var type: String
    public var name: String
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

        // cid: references point at the email's own parts. Longest first and
        // up to the end of the value, so cid:img1 leaves cid:img10 alone.
        var referencedCids = Set<String>()
        let cidParts = (email.attachments ?? []).compactMap { part -> (cid: String, url: String)? in
            guard let raw = part.cid, let blobId = part.blobId else { return nil }
            let cid = raw.trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
            guard !cid.isEmpty else { return nil }
            return (cid, blobURL(blobId: blobId, type: part.type, name: part.name))
        }
        for (cid, url) in cidParts.sorted(by: { $0.cid.count > $1.cid.count }) {
            // Bracketed only as a pair, so the ">" ending an unquoted tag stays.
            let escaped = NSRegularExpression.escapedPattern(for: cid)
            let pattern = "cid:(?:<" + escaped + ">|" + escaped + ")(?=[\"'\\s)>&,;]|$)"
            let replaced = content.replacingOccurrences(
                of: pattern, with: NSRegularExpression.escapedTemplate(for: url),
                options: [.regularExpression, .caseInsensitive])
            if replaced != content {
                content = replaced
                referencedCids.insert(cid)
            }
        }

        let attachments = (email.attachments ?? []).filter { part in
            if let cid = part.cid?.trimmingCharacters(in: CharacterSet(charactersIn: "<> ")),
                referencedCids.contains(cid)
            {
                return false
            }
            if let partId = part.partId, inlinePartIds.contains(partId) { return false }
            return true
        }

        let hasRemote = containsRemoteContent(content)
        let ownColors = specifiesColors(content)
        var blobs: [String: BlobFile] = [:]
        for part in parts + (email.attachments ?? []) {
            guard let blobId = part.blobId else { continue }
            blobs[blobId] = BlobFile(type: part.type, name: part.name ?? "file")
        }
        return RenderedMessage(
            html: document(body: content, allowRemote: allowRemoteContent, ownColors: ownColors),
            hasRemoteContent: hasRemote,
            usesOwnColors: ownColors,
            attachments: attachments,
            blobs: blobs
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
    /// document tidy and stops refreshes and frames. Repeated until nothing
    /// changes, so a tag split by another (`<scr<script></script>ipt>`)
    /// does not come back together; nested deeper than any real mail, the
    /// body is shown as text.
    static func sanitize(_ html: String) -> String {
        var result = html
        for _ in 0..<8 {
            let next = sanitizeOnce(result)
            if next == result { return result }
            result = next
        }
        return "<pre>" + escape(result) + "</pre>"
    }

    /// Dropped with what they hold when closed, else the tag alone.
    private static let droppedWithContent: Set<String> = [
        "script", "iframe", "frame", "frameset", "object", "embed", "applet",
    ]
    private static let refreshingMeta: Set<String> = ["refresh", "content-security-policy", "set-cookie"]

    /// One pass, reading tags the way a browser does (a quote opens a value
    /// only after "=", a value may hold ">"), in time that grows with the
    /// length: event handlers go, as do scripts, frames, `<base>` and
    /// refreshing `<meta>`.
    static func sanitizeOnce(_ html: String) -> String {
        let s = Array(html.unicodeScalars)
        var out = String.UnicodeScalarView()
        var closers = Closers(s)
        var i = 0
        while i < s.count {
            guard s[i] == "<", i + 1 < s.count, s[i + 1].properties.isAlphabetic else {
                out.append(s[i])
                i += 1
                continue
            }
            // Never closed: a browser drops the rest, and so does this.
            guard let tag = StartTag.read(s, at: i) else { break }
            // "<scr<script>": the first "<" is text here, so the tag inside
            // is read (and dropped) as one.
            if tag.name.contains("<") {
                out.append(s[i])
                i += 1
                continue
            }
            let name = tag.name.lowercased()
            if droppedWithContent.contains(name) {
                i = closers.end(of: name, after: tag.end) ?? tag.end
                continue
            }
            if name == "base"
                || name == "meta" && tag.attributes.contains(where: {
                    $0.name.lowercased() == "http-equiv"
                        && refreshingMeta.contains(($0.value ?? "").trimmingCharacters(in: .whitespaces).lowercased())
                })
            {
                i = tag.end
                continue
            }
            out.append(contentsOf: cleaned(tag, in: s).unicodeScalars)
            i = tag.end
        }
        return String(out)
    }

    /// A start tag rebuilt without event handlers; a value that would run
    /// script or names the app's own `keel-blob:` URLs (only the app's may
    /// load the email's parts) becomes `about:blank#`.
    private static func cleaned(_ tag: StartTag, in s: [Unicode.Scalar]) -> String {
        var text = "<" + tag.name
        for attribute in tag.attributes where !attribute.name.lowercased().hasPrefix("on") {
            if let value = attribute.value, runsOrLoadsBlobs(value) {
                text += " " + attribute.name + "=\"about:blank#\""
            } else {
                text += " " + String(String.UnicodeScalarView(s[attribute.raw]))
            }
        }
        // "/>" kept for SVG, unless the "/" ends an unquoted value.
        if tag.end >= 2, s[tag.end - 2] == "/", (tag.attributes.last?.raw.upperBound ?? 0) < tag.end - 1 {
            text += "/"
        }
        return text + ">"
    }

    struct Attribute {
        var name: String
        var value: String?
        /// The whole of it in the source: name, "=" and value.
        var raw: Range<Int>
    }

    struct StartTag {
        var name: String
        var attributes: [Attribute]
        /// Just after its ">".
        var end: Int

        static func isSpace(_ c: Unicode.Scalar) -> Bool {
            c == " " || c == "\t" || c == "\n" || c == "\r" || c == "\u{0C}"
        }

        /// The tag starting with the "<" at `start`; nil when no ">" ends it.
        static func read(_ s: [Unicode.Scalar], at start: Int) -> StartTag? {
            let n = s.count
            var i = start + 1
            while i < n, !isSpace(s[i]), s[i] != "/", s[i] != ">" { i += 1 }
            let name = String(String.UnicodeScalarView(s[(start + 1)..<i]))
            var attributes: [Attribute] = []
            while i < n {
                if s[i] == ">" { return StartTag(name: name, attributes: attributes, end: i + 1) }
                if isSpace(s[i]) || s[i] == "/" {
                    i += 1
                    continue
                }
                // A name (it may begin with "=" or a quote), then maybe a value.
                let begin = i
                i += 1
                while i < n, !isSpace(s[i]), s[i] != "/", s[i] != ">", s[i] != "=" { i += 1 }
                let attributeName = String(String.UnicodeScalarView(s[begin..<i]))
                var value: String?
                var j = i
                while j < n, isSpace(s[j]) { j += 1 }
                if j < n, s[j] == "=" {
                    j += 1
                    while j < n, isSpace(s[j]) { j += 1 }
                    if j < n, s[j] == "\"" || s[j] == "'" {
                        let quote = s[j]
                        var k = j + 1
                        while k < n, s[k] != quote { k += 1 }
                        guard k < n else { return nil }
                        value = String(String.UnicodeScalarView(s[(j + 1)..<k]))
                        i = k + 1
                    } else {
                        var k = j
                        while k < n, !isSpace(s[k]), s[k] != ">" { k += 1 }
                        value = String(String.UnicodeScalarView(s[j..<k]))
                        i = k
                    }
                }
                attributes.append(Attribute(name: attributeName, value: value, raw: begin..<i))
            }
            return nil
        }
    }

    /// Where `</name …>` ends, for elements dropped with their content.
    /// Remembers what it found and where there is none, so a body full of
    /// unclosed `<script>` is still read once.
    private struct Closers {
        let s: [Unicode.Scalar]
        private var found: [String: (start: Int, end: Int)] = [:]
        private var noneFrom: [String: Int] = [:]

        init(_ s: [Unicode.Scalar]) { self.s = s }

        mutating func end(of name: String, after from: Int) -> Int? {
            if let none = noneFrom[name], from >= none { return nil }
            if let hit = found[name], hit.start >= from { return hit.end }
            let target = Array(("</" + name).unicodeScalars)
            var i = from
            while i + target.count <= s.count {
                if zip(target.indices, target).allSatisfy({ lower(s[i + $0.0]) == $0.1 }) {
                    let after = i + target.count
                    if after == s.count || StartTag.isSpace(s[after]) || s[after] == "/" || s[after] == ">" {
                        var k = after
                        while k < s.count, s[k] != ">" { k += 1 }
                        let end = min(k + 1, s.count)
                        found[name] = (i, end)
                        return end
                    }
                }
                i += 1
            }
            noneFrom[name] = from
            return nil
        }

        private func lower(_ c: Unicode.Scalar) -> Unicode.Scalar {
            ("A"..."Z").contains(c) ? Unicode.Scalar(c.value + 32)! : c
        }
    }

    /// A URL value starting with `javascript:` or `vbscript:`, or
    /// `keel-blob:` anywhere (a style's `url()` too); also written with
    /// character references, CSS escapes or broken up by spaces.
    static func runsOrLoadsBlobs(_ value: String) -> Bool {
        var text = value
        if text.contains("&") {
            for (entity, plain) in ["&colon;": ":", "&tab;": "", "&newline;": ""] {
                text = text.replacingOccurrences(of: entity, with: plain, options: .caseInsensitive)
            }
            text = replacing(text, pattern: "&#(x[0-9a-f]+|[0-9]+);?") { digits in
                digits.lowercased().hasPrefix("x") ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits, radix: 10)
            }
        }
        if text.contains("\\") {
            text = replacing(text, pattern: "\\\\([0-9a-f]{1,6})\\s?") { UInt32($0, radix: 16) }
            text = text.replacingOccurrences(of: "\\", with: "")
        }
        let squeezed = String(
            String.UnicodeScalarView(text.lowercased().unicodeScalars.filter { $0.value > 0x20 && !$0.properties.isWhitespace }))
        return squeezed.hasPrefix("javascript:") || squeezed.hasPrefix("vbscript:") || squeezed.contains("\(blobScheme):")
    }

    /// Each match of `pattern` (case-insensitive) becomes the character its
    /// first group's number names.
    private static func replacing(_ text: String, pattern: String, number: (String) -> UInt32?) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return text }
        let source = text as NSString
        var result = ""
        var last = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            result += source.substring(with: NSRange(location: last, length: match.range.location - last))
            if let value = number(source.substring(with: match.range(at: 1))), let scalar = Unicode.Scalar(value) {
                result.unicodeScalars.append(scalar)
            }
            last = match.range.location + match.range.length
        }
        return result + source.substring(from: last)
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
