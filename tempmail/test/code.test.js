import { test } from "node:test";
import assert from "node:assert/strict";
import { findCode, htmlToText } from "../src/code.js";

// The same cases as `TempMailTests.findsTheCode` in KeelCoreTests.swift.
const cases = [
  ["您的验证码为482913，5分钟内有效", null, "482913"],
  ["[GitHub] Please verify your device", "Verification code: 482913 If you did not try to sign in", "482913"],
  ["G-482913 is your Google verification code", null, "482913"],
  ["Your code is 123 456", null, "123456"],
  ["Sign in to Slack", "Your confirmation code is K7M2QX. Enter it in your browser", "K7M2QX"],
  ["認証コード", "あなたの認証コードは 5839 です。", "5839"],
  ["Welcome to Notion", "Here is your login code: 9921-3345", "99213345"],
  ["Verify your email", "Click the link below to verify your email address. Code 004512", "004512"],
  ["Your verification code is 2026", null, "2026"],
  ["Sign in", "Your code is:\n123 456\n\nThanks", "123456"],
  ["登录", "验证码：\nK7M2QX", "K7M2QX"],
  ["验证码：2000", null, "2000"],
];

for (const [subject, text, code] of cases) {
  test(`finds ${code} in ${JSON.stringify(subject)}`, () => {
    assert.equal(findCode(subject, text), code);
  });
}

test("leaves other mail alone", () => {
  assert.equal(findCode("Keel 周报 · 第 12 期", "这周发生了三件事：推送更省电、草稿不丢"), null);
  assert.equal(findCode("你的 12 月账单", "你好，本月共消费 1280 元"), null);
  assert.equal(findCode("Your 2026 verification code", null), null);
});

test("reads a code out of HTML", () => {
  const html = "<html><head><style>p{color:red}</style></head><body><p>Your code is</p><div><b>731&nbsp;204</b></div></body></html>";
  assert.equal(findCode("Sign in", htmlToText(html)), "731204");
  assert.equal(htmlToText("a &amp;lt; &#x4e2d;&#25991; &#99999999;"), "a &lt; 中文");
});

test("reads CRLF as LF, as the app does", () => {
  for (const text of ["Your code is:\n\nSee below\n\n482913", "验证码\n123456\n\n订单 2048", "Code\n\n\nK7M2QX"]) {
    assert.equal(findCode(null, text.replace(/\n/g, "\r\n")), findCode(null, text));
  }
  assert.equal(htmlToText("<p>a</p>\r\n\r\n\r\n<p>b</p>"), htmlToText("<p>a</p>\n\n\n<p>b</p>"));
});
