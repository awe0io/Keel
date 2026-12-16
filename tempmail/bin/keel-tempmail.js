#!/usr/bin/env node
// keel-tempmail serve   HTTP: REST API under /v1 and MCP at /mcp
// keel-tempmail mcp     MCP over stdio, for a local MCP client
//
// Settings come from the environment, see tempmail/README.md.

import { createInterface } from "node:readline";
import { ApiError, JMAPClient, SignInGuard } from "../src/jmap.js";
import { TempMail } from "../src/tempmail.js";
import { handleMessage } from "../src/mcp.js";
import { basic, serve } from "../src/server.js";

const env = process.env;
const command = process.argv[2];

function fail(message) {
  console.error(`keel-tempmail: ${message}`);
  process.exit(1);
}

const stalwartUrl = env.KEEL_STALWART_URL;
if (!["serve", "mcp"].includes(command)) {
  console.error("用法：keel-tempmail serve | mcp（设置见 tempmail/README.md）");
  process.exit(command ? 1 : 0);
}
if (!stalwartUrl) fail("要设置 KEEL_STALWART_URL（Stalwart 的地址，例如 https://mail.example.com）");
try {
  new URL(stalwartUrl);
} catch {
  fail(`KEEL_STALWART_URL 不是有效的地址：${stalwartUrl}`);
}
const user = env.KEEL_USER;
const password = env.KEEL_PASSWORD;

if (command === "serve") {
  const apiToken = env.KEEL_API_TOKEN || undefined;
  if (apiToken && (!user || !password)) fail("设了 KEEL_API_TOKEN 就要同时设 KEEL_USER 和 KEEL_PASSWORD（应用密码）");
  if (apiToken && apiToken.length < 24) fail("KEEL_API_TOKEN 太短，至少 24 个字符（例如 openssl rand -hex 24）");
  const port = Number(env.PORT ?? 8787);
  const host = env.HOST ?? "127.0.0.1";
  const allowedOrigins = (env.KEEL_ALLOWED_ORIGINS ?? "").split(",").map((origin) => origin.trim()).filter(Boolean);
  await serve({ stalwartUrl, apiToken, user, password, allowedOrigins }, { port, host });
  console.error(`keel-tempmail 在 http://${host}:${port} 上（REST /v1，MCP /mcp），连 ${stalwartUrl}`);
} else {
  if (!user || !password) fail("stdio 模式要设置 KEEL_USER 和 KEEL_PASSWORD（应用密码）");
  const client = new JMAPClient(stalwartUrl, basic(user, password), { guard: new SignInGuard() });
  const mail = new TempMail(client);
  const lines = createInterface({ input: process.stdin, crlfDelay: Infinity });
  const write = (message) => process.stdout.write(JSON.stringify(message) + "\n");
  for await (const line of lines) {
    if (!line.trim()) continue;
    let message;
    try {
      message = JSON.parse(line);
    } catch {
      write({ jsonrpc: "2.0", id: null, error: { code: -32700, message: "Parse error" } });
      continue;
    }
    // One at a time would hold a ping behind a wait for a code.
    const answer = (one) =>
      handleMessage(one, { openMail: () => mail }).catch((error) =>
        one?.id === undefined
          ? null
          : { jsonrpc: "2.0", id: one.id, error: { code: -32001, message: error instanceof ApiError ? error.message : String(error) } },
      );
    if (Array.isArray(message)) {
      Promise.all(message.map(answer)).then((all) => {
        const answers = all.filter(Boolean);
        if (answers.length) write(answers);
      });
    } else {
      answer(message).then((one) => one && write(one));
    }
  }
}
