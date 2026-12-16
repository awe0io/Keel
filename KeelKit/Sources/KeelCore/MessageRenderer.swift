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
        // cid: references point at the email's own parts: the attachments,
        // and images in the body itself (a multipart/mixed message has them
        // there).
        var cidURLs: [String: String] = [:]
        for part in parts + (email.attachments ?? []) {
            guard let cid = cidKey(part.cid), let blobId = part.blobId else { continue }
            cidURLs[cid] = cidURLs[cid] ?? blobURL(blobId: blobId, type: part.type, name: part.name)
        }
        var fragments: [String] = []
        var images: [(marker: String, cid: String?, html: String)] = []
        // Where inline images go, found again after the HTML is cleaned. Not
        // a fixed string: one written into the mail (inside an attribute,
        // say) would be replaced by markup there and break out of it (#73).
        let markerToken = UUID().uuidString
        var inlinePartIds = Set<String>()
        for part in parts {
            let type = part.type.lowercased()
            if type == "text/html", let value = bodyValue(email, part) {
                fragments.append(sanitize(value))
            } else if type.hasPrefix("text/"), let value = bodyValue(email, part) {
                fragments.append(plainTextToHTML(value))
            } else if part.isImage, let blobId = part.blobId {
                if let partId = part.partId { inlinePartIds.insert(partId) }
                // Placed after the cids are read: one the HTML shows already
                // is not shown again.
                let marker = "\u{FFFC}keel-image-\(markerToken)-\(images.count)\u{FFFC}"
                images.append(
                    (marker, cidKey(part.cid), "<img src=\"\(blobURL(blobId: blobId, type: part.type, name: part.name))\">"))
                fragments.append(marker)
            }
        }
        if fragments.isEmpty, let preview = email.preview {
            fragments.append(plainTextToHTML(preview))
        }
        var (content, referencedCids) = replacingCids(in: fragments.joined(separator: "\n"), with: cidURLs)
        for image in images {
            let shown = image.cid.map(referencedCids.contains) ?? false
            content = content.replacingOccurrences(of: image.marker, with: shown ? "" : image.html)
        }

        let attachments = (email.attachments ?? []).filter { part in
            if let cid = cidKey(part.cid), referencedCids.contains(cid) { return false }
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

    /// A Content-ID as looked up: without its brackets, any case.
    static func cidKey(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cid = raw.trimmingCharacters(in: CharacterSet(charactersIn: "<> ")).lowercased()
        return cid.isEmpty ? nil : cid
    }

    /// In a double-quoted value up to its quote (a "'" is part of it), in a
    /// single-quoted one likewise, elsewhere up to a quote, space or bracket.
    private static let cidReference = try! NSRegularExpression(
        pattern: #"(?<=")cid:(<[^<>"]+>|[^"<>\s]+)|(?<=')cid:(<[^<>']+>|[^'<>\s]+)|cid:(<[^<>\s"']+>|[^\s"'<>(),]+)"#,
        options: .caseInsensitive)

    /// Each `cid:` naming one of `urls` becomes its URL, read whole (so
    /// cid:img1 is not the start of cid:img10), with "&amp;" and
    /// percent-encoding (RFC 2392) undone; "&quot;" ending a style's
    /// url() and the "/" of an unquoted `<img src=cid:x/>` are not part of
    /// it. Returns the cids found.
    static func replacingCids(in html: String, with urls: [String: String]) -> (String, Set<String>) {
        guard !urls.isEmpty, html.range(of: "cid:", options: .caseInsensitive) != nil else { return (html, []) }
        let source = html as NSString
        var result = ""
        var found = Set<String>()
        var last = 0
        for match in cidReference.matches(in: html, range: NSRange(location: 0, length: source.length)) {
            guard let group = (1...3).map({ match.range(at: $0) }).first(where: { $0.location != NSNotFound }) else { continue }
            // Only where a page loads from: inside a tag (src, style) or a
            // style sheet. "cid:" written in the text is just text, and its
            // attachment still goes with a forward (#73).
            guard inMarkup(source, at: match.range.location) else { continue }
            let token = source.substring(with: group)
            // No Content-ID runs this long: left as written, so a body of
            // "cid:&a&a&a…" costs no more than reading it.
            guard token.utf16.count <= 256 else { continue }
            // Longest first: the whole token, then cut before each "&" (an
            // entity after it); and each without a closing "/", which goes
            // with it.
            var candidates = [(text: token, through: token)]
            var cut = token
            while let amp = cut.range(of: "&", options: .backwards) {
                cut = String(cut[..<amp.lowerBound])
                candidates.append((text: cut, through: cut))
            }
            candidates += candidates.filter { $0.text.hasSuffix("/") }.map { (text: String($0.text.dropLast()), through: $0.through) }
            for candidate in candidates where !candidate.text.isEmpty {
                let decoded = candidate.text.replacingOccurrences(of: "&amp;", with: "&", options: .caseInsensitive)
                guard let key = cidKey(decoded.removingPercentEncoding ?? decoded), let url = urls[key] else { continue }
                result += source.substring(with: NSRange(location: last, length: match.range.location - last))
                result += url
                last = group.location + candidate.through.utf16.count
                found.insert(key)
                break
            }
        }
        return (result + source.substring(from: last), found)
    }

    /// Whether `location` is inside a tag or a `<style>` element.
    static func inMarkup(_ source: NSString, at location: Int) -> Bool {
        let before = NSRange(location: 0, length: location)
        let open = source.range(of: "<", options: .backwards, range: before).location
        let close = source.range(of: ">", options: .backwards, range: before).location
        if open != NSNotFound, close == NSNotFound || open > close { return true }
        let style = source.range(of: "<style", options: [.backwards, .caseInsensitive], range: before).location
        let styleEnd = source.range(of: "</style", options: [.backwards, .caseInsensitive], range: before).location
        return style != NSNotFound && (styleEnd == NSNotFound || style > styleEnd)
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
    /// Elements a browser reads as text up to their end tag, but only in
    /// HTML: inside `<svg>` or `<math>` what they hold is markup. In mail
    /// with neither their text is kept as written; once one has opened, with
    /// no "<" left in it, which reads the same as text in HTML and can't open
    /// a tag in SVG.
    private static let rawText: Set<String> = ["style", "title", "textarea"]
    /// The same in HTML, but rare in mail: the tag goes and what it holds is
    /// cleaned as markup.
    private static let droppedTagOnly: Set<String> = ["xmp", "noembed", "noframes", "plaintext"]

    static func isLetter(_ c: Unicode.Scalar) -> Bool { ("a"..."z").contains(c) || ("A"..."Z").contains(c) }

    /// One pass, reading the way a browser does (a quote opens a value only
    /// after "=", a value may hold ">", comments and the content of `<style>`
    /// are not markup), in time that grows with the length: event handlers
    /// go, as do scripts, frames, `<base>`, `<link>` and `<meta http-equiv>`.
    static func sanitizeOnce(_ html: String) -> String {
        let s = Array(html.unicodeScalars)
        let n = s.count
        var out = String.UnicodeScalarView()
        var closers = Closers(s)
        // An `<svg>` or `<math>` has opened: from here on where the browser
        // reads HTML and where SVG isn't followed, so raw text is made safe
        // for both.
        var foreign = false
        var i = 0
        while i < n {
            guard s[i] == "<", i + 1 < n else {
                out.append(s[i])
                i += 1
                continue
            }
            let next = s[i + 1]
            if let end = cdataEnd(s, at: i) {
                // CDATA: in SVG it runs to "]]>", in HTML to the first ">"
                // with markup after it. Dropped, so neither reading lets
                // anything through.
                guard let end else { break }
                i = end
                continue
            }
            if next == "!" || next == "?" || next == "/" && !(i + 2 < n && isLetter(s[i + 2])) {
                // A comment, doctype, CDATA or the like: inert, kept as is.
                // Never closed: a browser drops the rest, and so does this.
                guard let end = commentEnd(s, at: i) else { break }
                out.append(contentsOf: s[i..<end])
                i = end
                continue
            }
            if next == "/" {
                // An end tag: whatever attributes it has mean nothing, and go.
                guard let tag = StartTag.read(s, at: i + 1) else { break }
                out.append(contentsOf: ("</" + tag.name + ">").unicodeScalars)
                i = tag.end
                continue
            }
            guard isLetter(next) else {
                out.append(s[i])
                i += 1
                continue
            }
            guard let tag = StartTag.read(s, at: i) else { break }
            if let cut = tag.name.unicodeScalars.lastIndex(of: "<") {
                // "<scr<script>": shown as text up to the last "<", which is
                // read again from there, so the tag inside is read (and
                // dropped) as one.
                let resume = i + 1 + tag.name.unicodeScalars.distance(from: tag.name.unicodeScalars.startIndex, to: cut)
                for c in s[i..<resume] {
                    if c == "<" { out.append(contentsOf: "&lt;".unicodeScalars) } else { out.append(c) }
                }
                i = resume
                continue
            }
            let name = tag.name.lowercased()
            if droppedWithContent.contains(name) {
                i = closers.find(name, from: tag.end)?.end ?? tag.end
                continue
            }
            if droppedTagOnly.contains(name)
                // `<link>`: a stylesheet, prefetch or preconnect reaches out
                // past the CSP and the blocked remote images, and tells the
                // sender the mail was opened (#73).
                || name == "base" || name == "link"
                || name == "meta" && tag.attributes.contains(where: { $0.name.lowercased() == "http-equiv" })
            {
                i = tag.end
                continue
            }
            if name == "svg" || name == "math" { foreign = true }
            out.append(contentsOf: cleaned(tag, in: s).unicodeScalars)
            i = tag.end
            // "<title/>" in SVG is closed already; in HTML it is not, and
            // what follows, read here as markup, is only cleaned the more.
            let selfClosing = tag.end >= 2 && s[tag.end - 2] == "/"
                && (tag.attributes.last?.raw.upperBound ?? 0) < tag.end - 1
            if rawText.contains(name), !(foreign && selfClosing) {
                // Its text up to its end tag; after an `<svg>` or `<math>`
                // with "<" written another way (a CSS escape in a style). A
                // style that runs script or names the app's blob URLs loses it.
                let closer = closers.find(name, from: i)
                let stop = closer?.start ?? n
                let content = String(String.UnicodeScalarView(s[i..<stop]))
                if name == "style" && styleRunsOrLoadsBlobs(content) {
                    // Dropped.
                } else if !foreign {
                    out.append(contentsOf: s[i..<stop])
                } else {
                    let lessThan = name == "style" ? "\\3c " : "&lt;"
                    for k in i..<stop {
                        // A style's "<!--", the old wrapper CSS skips: in
                        // SVG it only opens a comment, as harmless.
                        let wrapper = name == "style" && k + 3 < stop
                            && s[k + 1] == "!" && s[k + 2] == "-" && s[k + 3] == "-"
                        if s[k] == "<" && !wrapper {
                            out.append(contentsOf: lessThan.unicodeScalars)
                        } else {
                            out.append(s[k])
                        }
                    }
                }
                i = stop
                if closer == nil { break }
            }
        }
        return String(out)
    }

    /// For a CDATA section at `start`: just past its "]]>", or nil inside
    /// when nothing ends it. Nil when there is none.
    static func cdataEnd(_ s: [Unicode.Scalar], at start: Int) -> Int?? {
        let open = Array("<![CDATA[".unicodeScalars)
        guard start + open.count <= s.count,
            zip(open.indices, open).allSatisfy({ s[start + $0.0] == $0.1 })
        else { return nil }
        var k = start + open.count
        while k + 2 < s.count {
            if s[k] == "]" && s[k + 1] == "]" && s[k + 2] == ">" { return .some(k + 3) }
            k += 1
        }
        return .some(nil)
    }

    /// Just past the end of the comment (or doctype, CDATA, processing
    /// instruction) starting at `start`, as a browser ends it; nil when
    /// nothing does.
    static func commentEnd(_ s: [Unicode.Scalar], at start: Int) -> Int? {
        let n = s.count
        func at(_ i: Int, _ text: String) -> Bool {
            let t = Array(text.unicodeScalars)
            return i + t.count <= n && zip(t.indices, t).allSatisfy { s[i + $0.0] == $0.1 }
        }
        if at(start, "<!--") {
            let body = start + 4
            if at(body, ">") { return body + 1 }
            if at(body, "->") { return body + 2 }
            var k = body
            while k < n {
                if at(k, "-->") { return k + 3 }
                if at(k, "--!>") { return k + 4 }
                k += 1
            }
            return nil
        }
        var k = start + 2
        while k < n, s[k] != ">" { k += 1 }
        return k < n ? k + 1 : nil
    }

    /// A start tag rebuilt without event handlers; a value that would run
    /// script or names the app's own `keel-blob:` URLs (only the app's may
    /// load the email's parts) becomes `about:blank#`.
    private static func cleaned(_ tag: StartTag, in s: [Unicode.Scalar]) -> String {
        var text = "<" + tag.name
        for attribute in tag.attributes where !attribute.name.lowercased().hasPrefix("on") {
            // SVG animation lists ("x;javascript:…") may set a link later on.
            let list = ["values", "to", "from", "by"].contains(attribute.name.lowercased())
            if let value = attribute.value, runsOrLoadsBlobs(value, anywhere: list) {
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

        /// The next `</name …>` at or after `from`: where it starts, and
        /// just past its ">".
        mutating func find(_ name: String, from: Int) -> (start: Int, end: Int)? {
            if let none = noneFrom[name], from >= none { return nil }
            if let hit = found[name], hit.start >= from { return hit }
            let target = Array(("</" + name).unicodeScalars)
            var i = from
            while i + target.count <= s.count {
                if zip(target.indices, target).allSatisfy({ lower(s[i + $0.0]) == $0.1 }) {
                    let after = i + target.count
                    if after == s.count || StartTag.isSpace(s[after]) || s[after] == "/" || s[after] == ">" {
                        var k = after
                        while k < s.count, s[k] != ">" { k += 1 }
                        let hit = (start: i, end: min(k + 1, s.count))
                        found[name] = hit
                        return hit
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
    static func runsOrLoadsBlobs(_ value: String, anywhere: Bool = false) -> Bool {
        let squeezed = normalized(value)
        let runs = anywhere
            ? squeezed.contains("javascript:") || squeezed.contains("vbscript:")
            : squeezed.hasPrefix("javascript:") || squeezed.hasPrefix("vbscript:")
        return runs || squeezed.contains("\(blobScheme):")
    }

    /// A style sheet that names the app's blob URLs anywhere, or loads a
    /// script URL. Not any mention of "javascript:": a highlighter's
    /// `.language-javascript:before` is fine.
    static func styleRunsOrLoadsBlobs(_ css: String) -> Bool {
        let squeezed = normalized(css)
        if squeezed.contains("\(blobScheme):") { return true }
        return squeezed.range(
            of: #"(url\(|@import|image-set\()['"]?(javascript|vbscript):"#, options: .regularExpression) != nil
    }

    /// Lowercased, with character references and CSS escapes read and
    /// spaces and controls gone, as a browser reads a URL.
    private static func normalized(_ value: String) -> String {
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
        return String(
            String.UnicodeScalarView(text.lowercased().unicodeScalars.filter { $0.value > 0x20 && !$0.properties.isWhitespace }))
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
