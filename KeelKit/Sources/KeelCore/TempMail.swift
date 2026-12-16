import Foundation
import JMAP

/// Temporary addresses: masked addresses that expire, made with one tap to
/// take a sign-up code and then forgotten.
public enum TempMail {
    /// The description Keel gives the temporary addresses it makes. Only
    /// these count as temporary: an address with an expiry made in the web
    /// admin or elsewhere stays a masked address, and is never cleared.
    public static let marker = "临时邮箱"

    /// The folder their mail is filed in, out of the inbox.
    public static let folderName = "临时邮箱"

    public static func isOurs(_ address: MaskedEmail) -> Bool {
        address.expiresAt != nil && address.description == marker
    }

    /// The start of a new address, e.g. `calm_otter27`. Stalwart takes
    /// lowercase letters, digits and `_` here and adds its own random part
    /// after a dot (`calm_otter27.a7tfuufyk12wqdhc0f3zbpfp@example.com`).
    public static func randomPrefix<G: RandomNumberGenerator>(using generator: inout G) -> String {
        let adjective = adjectives.randomElement(using: &generator)!
        let animal = animals.randomElement(using: &generator)!
        let number = Int.random(in: 10...99, using: &generator)
        return "\(adjective)_\(animal)\(number)"
    }

    public static func randomPrefix() -> String {
        var generator = SystemRandomNumberGenerator()
        return randomPrefix(using: &generator)
    }

    static let adjectives = [
        "calm", "quiet", "brave", "lucky", "sunny", "misty", "swift", "merry", "gentle", "silver",
        "amber", "cozy", "rapid", "bold", "witty", "snowy", "rainy", "jolly", "noble", "mellow",
    ]
    static let animals = [
        "otter", "panda", "fox", "koala", "heron", "lynx", "finch", "tiger", "whale", "moose",
        "bison", "crane", "gecko", "lemur", "raven", "seal", "yak", "zebra", "owl", "hare",
    ]

    /// Whether the email was sent to the address (To, Cc or Bcc).
    public static func isAddressed(_ email: Email, to address: String) -> Bool {
        let wanted = address.lowercased()
        let recipients = (email.to ?? []) + (email.cc ?? []) + (email.bcc ?? [])
        return recipients.contains { $0.email.lowercased() == wanted }
    }
}

/// The one-time code in a sign-up or sign-in email: "验证码：482913",
/// "Your code is 123 456", "G-482913 is your Google verification code".
public enum VerificationCode {
    /// Words that say a code is near.
    private static let keywords =
        #"(?i:验证码|校验码|驗證碼|动态码|動態碼|确认码|確認碼|安全码|登录码|认证码|認証コード|確認コード|ワンタイム|인증번호|verification|verify|one[- ]time|passcode|security code|login code|sign[- ]?in code|\bcode\b|\bOTP\b|\bPIN\b|\b2FA\b)"#

    /// 4 to 8 digits, maybe split once by a space or a hyphen ("123 456"),
    /// or 4 to 8 capitals and digits with at least one of each ("K7M2QX").
    /// Bounded by ASCII only: in "验证码为482913" the code touches Chinese.
    private static let token = #"(?<![A-Za-z0-9])(?:\d{3,4}[ -]\d{3,4}|\d{4,8}|(?=[A-Z0-9]*\d)(?=[A-Z0-9]*[A-Z])[A-Z0-9]{4,8})(?![A-Za-z0-9-])"#

    /// Up to 24 characters between the word and the code, across one line
    /// break ("Your code is:\n123 456") but not a blank line.
    private static let gap = #"(?:(?!\n[ \t]*\n)[^\d]){0,24}?"#
    private static let after = try! NSRegularExpression(
        pattern: keywords + gap + "(" + token + ")", options: [])
    private static let before = try! NSRegularExpression(
        pattern: "(" + token + ")" + gap + keywords, options: [])
    private static let keyword = try! NSRegularExpression(pattern: keywords)
    private static let digits = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9.,:/])\d{4,8}(?![A-Za-z0-9.,:/-])"#)

    /// The code in the subject or the text, without its separator.
    public static func find(subject: String?, text: String?) -> String? {
        // CRLF as LF: a blank line ends the gap whichever way it was written,
        // as in the Node service (#73).
        func lines(_ value: String?) -> String? {
            value?.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        }
        let subject = lines(subject)
        let text = lines(text)
        for part in [subject, text].compactMap({ $0 }) where !part.isEmpty {
            if let code = near(part) { return code }
        }
        // A code email may name it only once and give the number elsewhere:
        // then the first standalone number that is not a year.
        let all = [subject, text].compactMap { $0 }.joined(separator: "\n")
        let range = NSRange(all.startIndex..., in: all)
        guard keyword.firstMatch(in: all, range: range) != nil else { return nil }
        for match in digits.matches(in: all, range: range) {
            let number = (all as NSString).substring(with: match.range)
            if !isYear(number) { return number }
        }
        return nil
    }

    public static func find(in email: Email) -> String? {
        find(subject: email.subject, text: email.preview)
    }

    private static func near(_ text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        // Whichever comes first: "验证码 482913" or "482913 is your code".
        let matches = [(after, true), (before, false)].compactMap { regex, labelled in
            regex.firstMatch(in: text, range: range).map { ($0, labelled) }
        }
        for (match, labelled) in matches.sorted(by: { $0.0.range.location < $1.0.range.location }) {
            let code = (text as NSString).substring(with: match.range(at: 1))
            let clean = code.filter { $0 != " " && $0 != "-" }
            // Plain words ("CODE", "PIN") are not codes. A year before the
            // word ("your 2026 verification") is not either; right after it
            // ("验证码：2026") it is the code.
            if clean.allSatisfy(\.isLetter) || (!labelled && isYear(clean)) { continue }
            return clean
        }
        return nil
    }

    private static func isYear(_ number: String) -> Bool {
        guard number.count == 4, let value = Int(number) else { return false }
        return (1990...2099).contains(value)
    }
}
