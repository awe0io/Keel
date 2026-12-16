// The HTTP and MCP sides against a stand-in for Stalwart that turns every
// credential down: routing, methods and what a rejection looks like.
import { test, before, after } from "node:test";
import assert from "node:assert/strict";
import { serve } from "../src/server.js";

let server;
let base;
let calls = 0;

before(async () => {
  const fetch = async () => {
    calls++;
    return new Response("", { status: 401 });
  };
  server = await serve({ stalwartUrl: "http://127.0.0.1:9", allowedOrigins: [], fetch }, { port: 0 });
  base = `http://127.0.0.1:${server.address().port}`;
});

after(() => server?.close());

const auth = { Authorization: "Basic dTpw" };

test("an unknown path is a 404 with a JSON error", async () => {
  const response = await fetch(`${base}/v1/nothing`, { headers: auth });
  assert.equal(response.status, 404);
  const body = await response.json();
  assert.equal(body.error.code, "notFound");
});

test("a known path with another method is a 405, before credentials are tried", async () => {
  const before = calls;
  const response = await fetch(`${base}/v1/messages/abc`, { method: "DELETE", headers: auth });
  assert.equal(response.status, 405);
  assert.equal((await response.json()).error.code, "methodNotAllowed");
  assert.equal(calls, before);
});

test("credentials Stalwart turns down come back as a 401", async () => {
  const response = await fetch(`${base}/v1/addresses`, { headers: auth });
  assert.equal(response.status, 401);
  assert.equal((await response.json()).error.code, "unauthorized");
});

test("MCP only takes POST", async () => {
  const response = await fetch(`${base}/mcp`);
  assert.equal(response.status, 405);
  assert.equal(response.headers.get("allow"), "POST");
});

test("MCP that is not JSON is a parse error", async () => {
  const response = await fetch(`${base}/mcp`, { method: "POST", body: "{nope", headers: { "Content-Type": "application/json" } });
  assert.equal(response.status, 400);
  assert.equal((await response.json()).error.code, -32700);
});

test("MCP handshake needs no credentials, a tool call does", async () => {
  const post = (message, headers = {}) =>
    fetch(`${base}/mcp`, { method: "POST", body: JSON.stringify(message), headers: { "Content-Type": "application/json", ...headers } });
  const hello = await post({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "t", version: "1" } } });
  assert.equal(hello.status, 200);
  assert.ok((await hello.json()).result.serverInfo);
  const before = calls;
  const call = await post({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "list_addresses", arguments: {} } });
  assert.equal(call.status, 401);
  assert.equal(calls, before);
});
