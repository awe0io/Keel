// The one-time code in a sign-up or sign-in email: "验证码：482913",
// "Your code is 123 456", "G-482913 is your Google verification code".
// A port of `VerificationCode` in KeelKit/Sources/KeelCore/TempMail.swift:
// change both together, the tests share their cases.

/** Makes the ASCII letters of a pattern match either case, leaving escapes
 * such as `\b` alone. The code itself stays case-sensitive (`[A-Z]`). */
function anyCase(pattern) {
  let out = "";
  for (let i = 0; i < pattern.length; i++) {
    const c = pattern[i];
    if (c === "\\") {
      out += c + pattern[++i];
    } else if (/[a-zA-Z]/.test(c)) {
      out += `[${c.toLowerCase()}${c.toUpperCase()}]`;
    } else {
      out += c;
    }
  }
  return out;
}

/** Words that say a code is near. */
const keywords = `(?:${[
  "验证码", "校验码", "驗證碼", "动态码", "動態碼", "确认码", "確認碼", "安全码", "登录码", "认证码",
  "認証コード", "確認コード", "ワンタイム", "인증번호",
  anyCase("verification"), anyCase("verify"), anyCase("one[- ]time"), anyCase("passcode"),
  anyCase("security code"), anyCase("login code"), anyCase("sign[- ]?in code"),
  anyCase("\\bcode\\b"), anyCase("\\bOTP\\b"), anyCase("\\bPIN\\b"), anyCase("\\b2FA\\b"),
].join("|")})`;

/** 4 to 8 digits, maybe split once by a space or a hyphen ("123 456"), or 4
 * to 8 capitals and digits with at least one of each ("K7M2QX"). Bounded by
 * ASCII only: in "验证码为482913" the code touches Chinese. */
const token =
  String.raw`(?<![A-Za-z0-9])(?:\d{3,4}[ \-]\d{3,4}|\d{4,8}|(?=[A-Z0-9]*\d)(?=[A-Z0-9]*[A-Z])[A-Z0-9]{4,8})(?![A-Za-z0-9\-])`;

/** Up to 24 characters between the word and the code, across one line break
 * ("Your code is:\n123 456") but not a blank line. */
const gap = String.raw`(?:(?!\n[ \t]*\n)[^\d]){0,24}?`;

const after = new RegExp(keywords + gap + "(" + token + ")", "u");
const before = new RegExp("(" + token + ")" + gap + keywords, "u");
const keyword = new RegExp(keywords, "u");
const digits = new RegExp(String.raw`(?<![A-Za-z0-9.,:\/])\d{4,8}(?![A-Za-z0-9.,:\/\-])`, "gu");

function isYear(number) {
  if (number.length !== 4 || !/^\d+$/.test(number)) return false;
  const value = Number(number);
  return value >= 1990 && value <= 2099;
}

function near(text) {
  // Whichever comes first: "验证码 482913" or "482913 is your code".
  const matches = [
    [after.exec(text), true],
    [before.exec(text), false],
  ].filter(([match]) => match);
  matches.sort((a, b) => a[0].index - b[0].index);
  for (const [match, labelled] of matches) {
    const clean = match[1].replace(/[ -]/g, "");
    // Plain words ("CODE", "PIN") are not codes. A year before the word
    // ("your 2026 verification") is not either; right after it ("验证码：2026")
    // it is the code.
    if (/^[A-Za-z]+$/.test(clean) || (!labelled && isYear(clean))) continue;
    return clean;
  }
  return null;
}

/** The code in the subject or the text, without its separator, or null. */
export function findCode(subject, text) {
  // CRLF as LF: a blank line between "\r\n"s still ends the gap, as in the app (#73).
  subject = subject?.replace(/\r\n?/g, "\n");
  text = text?.replace(/\r\n?/g, "\n");
  for (const part of [subject, text]) {
    if (!part) continue;
    const code = near(part);
    if (code) return code;
  }
  // A code email may name it only once and give the number elsewhere: then
  // the first standalone number that is not a year.
  const all = [subject, text].filter((part) => part != null).join("\n");
  if (!keyword.test(all)) return null;
  for (const match of all.matchAll(digits)) {
    if (!isYear(match[0])) return match[0];
  }
  return null;
}

/** Plain text of an HTML body, good enough to look for a code in. */
export function htmlToText(html) {
  return html
    .replace(/\r\n?/g, "\n")
    .replace(/<(script|style|head)[\s\S]*?<\/\1>/gi, " ")
    .replace(/<br\s*\/?>/gi, "\n")
    .replace(/<\/(p|div|tr|li|h[1-6]|table)>/gi, "\n")
    .replace(/<[^>]+>/g, " ")
    .replace(/&nbsp;/gi, " ")
    .replace(/&lt;/gi, "<")
    .replace(/&gt;/gi, ">")
    .replace(/&quot;/gi, '"')
    .replace(/&#39;|&apos;/gi, "'")
    .replace(/&#(x[0-9a-f]+|\d+);/gi, (_, n) => {
      const value = n[0].toLowerCase() === "x" ? parseInt(n.slice(1), 16) : Number(n);
      return value > 0 && value <= 0x10ffff ? String.fromCodePoint(value) : " ";
    })
    .replace(/&amp;/gi, "&")
    .replace(/[ \t\f\v ]+/g, " ")
    .replace(/ *\n */g, "\n")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
}
