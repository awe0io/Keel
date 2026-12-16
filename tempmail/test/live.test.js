// Against a real Stalwart: scripts/dev-stalwart.sh start, then
// python3 scripts/demo-account.py --no-mail, then
// KEEL_STALWART_URL=http://127.0.0.1:18890 KEEL_STALWART_USER=lin@keel.test:keel-demo-pass npm test
// Skipped when KEEL_STALWART_URL is not set.

import { test, before, after } from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";
import { basic, serve } from "../src/server.js";

const url = process.env.KEEL_STALWART_URL;
const [user, password] = (process.env.KEEL_STALWART_USER ?? "lin@keel.test:keel-demo-pass").split(/:(.*)/s);
const skip = url ? false : "KEEL_STALWART_URL is not set";
const auth = url ? basic(user, password) : "";
const token = "test-token-0123456789abcdefghij";

let server;
let base;
/** The same service with a fixed token: it is that one account's. */
let tokenServer;
let tokenBase;

before(async () => {
  if (skip) return;
  server = await serve({ stalwartUrl: url, user, password }, { port: 0 });
  base = `http://127.0.0.1:${server.address().port}`;
  tokenServer = await serve({ stalwartUrl: url, apiToken: token, user, password }, { port: 0 });
  tokenBase = `http://127.0.0.1:${tokenServer.address().port}`;
});

after(() => {
  server?.close();
  tokenServer?.close();
});

async function api(method, path, { body, authorization = auth, at = base } = {}) {
  const response = await fetch(at + path, {
    method,
    headers: { ...(authorization ? { Authorization: authorization } : {}), ...(body ? { "Content-Type": "application/json" } : {}) },
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await response.text();
  return { status: response.status, body: text ? JSON.parse(text) : null, headers: response.headers };
}

/** Straight to Stalwart, as the test's own mail server. */
async function jmap(calls) {
  const session = await (await fetch(`${url}/jmap/session`, { headers: { Authorization: auth } })).json();
  const accountId = session.primaryAccounts["urn:ietf:params:jmap:mail"];
  const response = await fetch(new URL(session.apiUrl, url), {
    method: "POST",
    headers: { Authorization: auth, "Content-Type": "application/json" },
    body: JSON.stringify({
      using: ["urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail"],
      methodCalls: calls.map(([name, args], i) => [name, { accountId, ...args }, String(i)]),
    }),
  });
  return { accountId, answers: (await response.json()).methodResponses.map(([, args]) => args) };
}

/** Delivers a mail to the inbox, the way one sent to the address lands. */
async function deliver(to, subject, text, html) {
  const { accountId, answers } = await jmap([["Mailbox/get", { ids: null, properties: ["role"] }]]);
  const inbox = answers[0].list.find((b) => b.role === "inbox").id;
  const boundary = "b" + Math.random().toString(16).slice(2);
  const body = html
    ? [`Content-Type: multipart/alternative; boundary="${boundary}"`, "", `--${boundary}`,
      "Content-Type: text/plain; charset=utf-8", "", text, `--${boundary}`,
      "Content-Type: text/html; charset=utf-8", "", html, `--${boundary}--`].join("\r\n")
    : ["Content-Type: text/plain; charset=utf-8", "", text].join("\r\n");
  const raw = [
    "From: Example <noreply@example.org>",
    `To: ${to}`,
    `Subject: ${subject}`,
    `Date: ${new Date().toUTCString()}`,
    `Message-ID: <${Math.random().toString(16).slice(2)}@example.org>`,
    "MIME-Version: 1.0",
    body,
  ].join("\r\n");
  const upload = await fetch(`${url}/jmap/upload/${accountId}/`, {
    method: "POST",
    headers: { Authorization: auth, "Content-Type": "message/rfc822" },
    body: raw,
  });
  const { blobId } = await upload.json();
  const imported = await jmap([["Email/import", { emails: { m: { blobId, mailboxIds: { [inbox]: true } } } }]]);
  return imported.answers[0].created.m.id;
}

/** Puts a plain mail straight into a mailbox (by role), with keywords. */
async function place(role, to, subject, keywords = {}) {
  const { accountId, answers } = await jmap([["Mailbox/get", { ids: null, properties: ["role"] }]]);
  const box = answers[0].list.find((b) => b.role === role).id;
  const raw = [
    `From: ${user}`, `To: ${to}`, `Subject: ${subject}`, `Date: ${new Date().toUTCString()}`,
    `Message-ID: <${Math.random().toString(16).slice(2)}@keel.test>`, "MIME-Version: 1.0",
    "Content-Type: text/plain; charset=utf-8", "", "Written here",
  ].join("\r\n");
  const upload = await fetch(`${url}/jmap/upload/${accountId}/`, {
    method: "POST",
    headers: { Authorization: auth, "Content-Type": "message/rfc822" },
    body: raw,
  });
  const { blobId } = await upload.json();
  const imported = await jmap([["Email/import", { emails: { m: { blobId, mailboxIds: { [box]: true }, keywords } } }]]);
  return imported.answers[0].created.m.id;
}

async function mailboxesOf(id) {
  const { answers } = await jmap([
    ["Email/get", { ids: [id], properties: ["mailboxIds"] }],
    ["Mailbox/get", { ids: null, properties: ["name", "role"] }],
  ]);
  const boxes = new Map(answers[1].list.map((b) => [b.id, b.role ?? b.name]));
  return Object.keys(answers[0].list[0].mailboxIds).map((id) => boxes.get(id));
}

test("REST: make an address, get the code, read the mail, discard it", { skip }, async () => {
  const made = await api("POST", "/v1/addresses", { body: { minutes: 10 } });
  assert.equal(made.status, 201, JSON.stringify(made.body));
  const address = made.body;
  assert.match(address.email, /^[a-z]+_[a-z]+\d\d\.[a-z0-9]+@/);
  const minutesLeft = (new Date(address.expiresAt) - Date.now()) / 60_000;
  assert.ok(minutesLeft > 9 && minutesLeft <= 10, `expires in ${minutesLeft} minutes`);

  const listed = await api("GET", "/v1/addresses");
  assert.ok(listed.body.addresses.some((a) => a.id === address.id && !a.expired));

  // Nothing yet: waiting no time answers at once.
  const none = await api("GET", `/v1/addresses/${address.id}/code`);
  assert.equal(none.status, 200);
  assert.equal(none.body.code, null);

  // The code arrives while it waits.
  const waiting = api("GET", `/v1/addresses/${encodeURIComponent(address.email)}/code?wait=30`);
  await new Promise((resolve) => setTimeout(resolve, 1500));
  const mailId = await deliver(address.email, "Your sign-up code", "Here is your login code: 482913\n\nIt expires soon.");
  const got = await waiting;
  assert.equal(got.status, 200, JSON.stringify(got.body));
  assert.equal(got.body.code, "482913");
  assert.equal(got.body.message.id, mailId);

  // Filed out of the inbox, as the app does.
  assert.deepEqual(await mailboxesOf(mailId), ["临时邮箱"]);

  // A code only the whole HTML body holds.
  const htmlId = await deliver(
    address.email, "Welcome", "Open the HTML part", "<p>Welcome aboard. ".repeat(20) + "</p><p>Your code is <b>K7M2QX</b></p>");
  const messages = await api("GET", `/v1/addresses/${address.id}/messages`);
  assert.deepEqual(messages.body.messages.map((m) => m.id), [htmlId, mailId]);
  const read = await api("GET", `/v1/messages/${htmlId}`);
  assert.equal(read.status, 200);
  assert.equal(read.body.address, address.email);
  assert.match(read.body.html, /K7M2QX/);
  const newest = await api("GET", `/v1/addresses/${address.id}/code?since=${encodeURIComponent(new Date(Date.now() - 20_000).toISOString())}`);
  // The plain part only says "open the HTML": the code is still found.
  assert.equal(read.body.code, "K7M2QX");
  assert.equal(newest.body.code, "K7M2QX");
  assert.equal(newest.body.message.id, htmlId);

  // Mail not sent to a temporary address is not this API's to read.
  const other = await deliver(user, "Private", "Not for the API");
  assert.equal((await api("GET", `/v1/messages/${other}`)).status, 404);

  const gone = await api("DELETE", `/v1/addresses/${address.id}`);
  assert.equal(gone.status, 200, JSON.stringify(gone.body));
  assert.deepEqual(await mailboxesOf(mailId), ["trash"]);
  assert.deepEqual(await mailboxesOf(htmlId), ["trash"]);
  assert.equal((await api("GET", `/v1/addresses/${address.id}`)).status, 404);
});

test("REST: discarding an address leaves drafts, sent mail and mail another address still has", { skip }, async () => {
  const one = (await api("POST", "/v1/addresses", { body: { minutes: 10 } })).body;
  const two = (await api("POST", "/v1/addresses", { body: { minutes: 10 } })).body;
  const shared = await deliver(`${one.email}, ${two.email}`, "To both", "Sent to both addresses");
  const own = await deliver(one.email, "To one", "Only the first");
  const draft = await place("drafts", one.email, "A draft to it", { $draft: true, $seen: true });
  const sent = await place("sent", one.email, "A reply to it", { $seen: true });

  // Drafts and sent copies are not the address's mail.
  const listed = await api("GET", `/v1/addresses/${one.id}/messages`);
  const ids = listed.body.messages.map((m) => m.id);
  assert.ok(ids.includes(shared) && ids.includes(own), JSON.stringify(ids));
  assert.ok(!ids.includes(draft) && !ids.includes(sent), JSON.stringify(ids));

  assert.equal((await api("DELETE", `/v1/addresses/${one.id}`)).status, 200);
  assert.deepEqual(await mailboxesOf(own), ["trash"]);
  // The second address still has it.
  assert.deepEqual(await mailboxesOf(shared), ["临时邮箱"]);
  assert.deepEqual(await mailboxesOf(draft), ["drafts"]);
  assert.deepEqual(await mailboxesOf(sent), ["sent"]);

  // Once the second goes too, so does their mail.
  assert.equal((await api("DELETE", `/v1/addresses/${two.id}`)).status, 200);
  assert.deepEqual(await mailboxesOf(shared), ["trash"]);
  await jmap([["Email/set", { destroy: [draft, sent] }]]);
});

test("REST: bad input and missing credentials", { skip }, async () => {
  assert.equal((await api("POST", "/v1/addresses", { body: { minutes: 0 } })).body.error.code, "invalidArguments");
  const anonymous = await api("GET", "/v1/addresses", { authorization: "" });
  assert.equal(anonymous.status, 401);
  assert.match(anonymous.headers.get("www-authenticate"), /Basic/);
  assert.equal((await api("GET", "/v1/nope")).status, 404);
  assert.equal((await api("PUT", "/v1/addresses")).status, 405);
  // The fixed token stands for the configured account, and with one set
  // nothing else gets through, not even the account's own password.
  assert.equal((await api("GET", "/v1/addresses", { authorization: `Bearer ${token}`, at: tokenBase })).status, 200);
  assert.equal((await api("GET", "/v1/addresses", { at: tokenBase })).status, 401);
  assert.equal((await api("GET", "/v1/addresses", { authorization: "Bearer not-the-token", at: tokenBase })).status, 401);
});

test("REST: rejected credentials are not sent to Stalwart twice", { skip }, async () => {
  const wrong = basic(user, "wrong-password-for-test");
  let calls = 0;
  const counting = (input, init) => {
    calls += 1;
    return fetch(input, init);
  };
  const other = await serve({ stalwartUrl: url, fetch: counting }, { port: 0 });
  const otherBase = `http://127.0.0.1:${other.address().port}`;
  try {
    // At once, before the first answer is back: still one attempt.
    const burst = await Promise.all(
      Array.from({ length: 8 }, () => fetch(`${otherBase}/v1/addresses`, { headers: { Authorization: wrong } })),
    );
    assert.deepEqual(burst.map((r) => r.status), Array(8).fill(401));
    for (let i = 0; i < 3; i++) {
      const response = await fetch(`${otherBase}/v1/addresses`, { headers: { Authorization: wrong } });
      assert.equal(response.status, 401);
    }
    assert.equal(calls, 1);
  } finally {
    other.close();
  }
});

test("MCP over HTTP: handshake, tools, a code", { skip }, async () => {
  let id = 0;
  const rpc = async (method, params, authorization = auth) => {
    const response = await fetch(`${base}/mcp`, {
      method: "POST",
      headers: {
        ...(authorization ? { Authorization: authorization } : {}),
        "Content-Type": "application/json",
        Accept: "application/json, text/event-stream",
      },
      body: JSON.stringify({ jsonrpc: "2.0", id: ++id, method, params }),
    });
    return { status: response.status, body: await response.json() };
  };
  const hello = await rpc("initialize", { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "test", version: "1" } });
  assert.equal(hello.body.result.serverInfo.name, "keel-tempmail");
  assert.equal((await rpc("tools/list", {}, "")).status, 401);
  const tools = await rpc("tools/list", {});
  assert.ok(tools.body.result.tools.some((t) => t.name === "wait_for_temp_code"));

  const made = await rpc("tools/call", { name: "create_temp_address", arguments: { minutes: 5 } });
  const address = made.body.result.structuredContent;
  assert.match(address.email, /@/);
  await deliver(address.email, "验证码", "您的验证码为 731204，5 分钟内有效。");
  const code = await rpc("tools/call", { name: "wait_for_temp_code", arguments: { address: address.email, timeout_seconds: 20 } });
  assert.equal(code.body.result.structuredContent.code, "731204");
  const discarded = await rpc("tools/call", { name: "discard_temp_address", arguments: { address: address.id } });
  assert.equal(discarded.body.result.structuredContent.discarded, true);
  const missing = await rpc("tools/call", { name: "list_temp_messages", arguments: { address: address.id } });
  assert.equal(missing.body.result.isError, true);
});

test("MCP over stdio", { skip }, async () => {
  const bin = fileURLToPath(new URL("../bin/keel-tempmail.js", import.meta.url));
  const child = spawn(process.execPath, [bin, "mcp"], {
    env: { ...process.env, KEEL_STALWART_URL: url, KEEL_USER: user, KEEL_PASSWORD: password },
    stdio: ["pipe", "pipe", "inherit"],
  });
  const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  const ask = async (message) => {
    child.stdin.write(JSON.stringify(message) + "\n");
    return JSON.parse((await lines.next()).value);
  };
  try {
    const hello = await ask({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-06-18" } });
    assert.equal(hello.result.serverInfo.name, "keel-tempmail");
    child.stdin.write(JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }) + "\n");
    const listed = await ask({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "list_temp_addresses", arguments: {} } });
    assert.ok(Array.isArray(listed.result.structuredContent.addresses), JSON.stringify(listed));
  } finally {
    child.kill();
  }
});
