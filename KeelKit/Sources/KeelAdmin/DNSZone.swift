import Foundation

/// One line of the zone file Stalwart writes for a domain
/// (`x:Domain.dnsZoneFile`): `_dmarc.example.org. IN TXT "v=DMARC1; …"`.
public struct DNSRecord: Sendable, Hashable, Identifiable {
    public var id: Int
    /// As written, fully qualified, without the final dot.
    public var name: String
    public var type: String
    /// The record's data as a DNS host's form wants it: a TXT record's
    /// strings joined, without their quotes; anything else as written.
    public var value: String
    /// The line as it was, for copying into a zone file.
    public var line: String

    /// The name relative to the domain: `@` for the domain itself,
    /// `_dmarc` for `_dmarc.example.org`.
    public func host(in domain: String) -> String {
        let domain = domain.lowercased()
        let name = name.lowercased()
        if name == domain { return "@" }
        if name.hasSuffix("." + domain) { return String(self.name.dropLast(domain.count + 1)) }
        return self.name
    }

    /// What the record is for, to group them.
    public var purpose: Purpose {
        let name = name.lowercased()
        let first = name.split(separator: ".").first.map(String.init) ?? ""
        let value = value.lowercased()
        switch type {
        case "MX": return .receiving
        case "TXT" where value.hasPrefix("v=spf1"), "SPF": return .authentication
        case "TXT" where value.hasPrefix("v=dkim1") || name.contains("._domainkey."): return .authentication
        case "TXT" where first == "_dmarc" || name.contains("._bimi."): return .authentication
        case _ where first == "_mta-sts" || first == "mta-sts" || first == "_smtp": return .security
        case "TLSA", "CAA": return .security
        case "SRV": return .clients
        case _ where ["autoconfig", "autodiscover", "ua-auto-config", "_ua-auto-config"].contains(first):
            return .clients
        default: return .other
        }
    }

    public enum Purpose: Int, CaseIterable, Sendable, Comparable {
        /// MX.
        case receiving
        /// SPF, DKIM, DMARC, BIMI.
        case authentication
        /// MTA-STS, TLS reporting, DANE.
        case security
        /// Service records and autoconfiguration for mail apps.
        case clients
        case other

        public static func < (a: Purpose, b: Purpose) -> Bool { a.rawValue < b.rawValue }
    }
}

public enum DNSZone {
    /// The records in a zone file, in order. Comments, directives (`$TTL`)
    /// and lines that don't read as `name [ttl] [class] type data` are
    /// skipped. Data split over lines in parentheses is joined.
    public static func parse(_ text: String) -> [DNSRecord] {
        var records: [DNSRecord] = []
        for line in logicalLines(text) {
            let tokens = tokenize(line)
            guard tokens.count >= 3, !tokens[0].text.hasPrefix("$") else { continue }
            var index = 1
            // An optional TTL and class, in either order.
            while index < tokens.count - 1, !tokens[index].quoted,
                tokens[index].text.allSatisfy(\.isNumber) || classes.contains(tokens[index].text.uppercased())
            {
                index += 1
            }
            guard index < tokens.count - 1 else { continue }
            let type = tokens[index].text.uppercased()
            guard type.allSatisfy({ $0.isLetter || $0.isNumber }) else { continue }
            let data = tokens[(index + 1)...]
            let value =
                type == "TXT" || type == "SPF"
                ? data.map(\.text).joined()
                : data.map(\.text).joined(separator: " ")
            var name = tokens[0].text
            if name.hasSuffix(".") { name.removeLast() }
            records.append(DNSRecord(id: records.count, name: name, type: type, value: value, line: line))
        }
        return records
    }

    private static let classes: Set<String> = ["IN", "CH", "HS", "CS"]

    /// Lines with comments dropped and parenthesized data joined.
    private static func logicalLines(_ text: String) -> [String] {
        var lines: [String] = []
        var current = ""
        var depth = 0
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            var inQuote = false
            var escaped = false
            var kept = ""
            for character in raw {
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inQuote.toggle()
                } else if !inQuote {
                    if character == ";" { break }
                    if character == "(" {
                        depth += 1
                        kept.append(" ")
                        continue
                    }
                    if character == ")" {
                        depth = max(0, depth - 1)
                        kept.append(" ")
                        continue
                    }
                }
                kept.append(character)
            }
            current += current.isEmpty ? kept : " " + kept
            if depth == 0 {
                let trimmed = current.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty { lines.append(trimmed) }
                current = ""
            }
        }
        let rest = current.trimmingCharacters(in: .whitespaces)
        if !rest.isEmpty { lines.append(rest) }
        return lines
    }

    private struct Token {
        var text: String
        var quoted: Bool
    }

    /// Whitespace-separated, a quoted string being one token (its quotes
    /// and escapes removed).
    private static func tokenize(_ line: String) -> [Token] {
        var tokens: [Token] = []
        var current = ""
        var inQuote = false
        var quoted = false
        var escaped = false
        func flush() {
            if !current.isEmpty || quoted { tokens.append(Token(text: current, quoted: quoted)) }
            current = ""
            quoted = false
        }
        for character in line {
            if escaped {
                current.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "\"" {
                if inQuote {
                    inQuote = false
                    flush()
                } else {
                    flush()
                    inQuote = true
                    quoted = true
                }
            } else if character.isWhitespace && !inQuote {
                flush()
            } else {
                current.append(character)
            }
        }
        flush()
        return tokens
    }
}
