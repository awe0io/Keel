// The HTTP side without a Stalwart: what is turned away before any
// credentials are tried.
import { test, before, after } from "node:test";
import assert from "node:assert/strict";
import { serve } from "../src/server.js";

let server;
let base;
let calls = 0;

before(async () => {
  const fetch = async () => {
    calls++;
    return new Response("{}", { status: 500 });
  };
  server = await serve({ stalwartUrl: "http://127.0.0.1:9", allowedOrigins: ["https://app.example"], fetch }, { port: 0 });
  base = `http://127.0.0.1:${server.address().port}`;
});

after(() => server?.close());

test("web pages from origins not listed are turned away", async () => {
  const response = await fetch(`${base}/v1/addresses`, { headers: { Origin: "https://evil.example", Authorization: "Basic eDp5" } });
  assert.equal(response.status, 403);
  assert.equal(response.headers.get("access-control-allow-origin"), null);
  assert.equal(calls, 0);
});

test("a listed origin gets CORS headers", async () => {
  const response = await fetch(`${base}/health`, { headers: { Origin: "https://app.example" } });
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("access-control-allow-origin"), "https://app.example");
});

test("no credentials, no body read", async () => {
  const response = await fetch(`${base}/v1/addresses`, { method: "POST", body: "{}", headers: { "Content-Type": "application/json" } });
  assert.equal(response.status, 401);
  assert.equal(calls, 0);
});

test("MCP batches are capped", async () => {
  const batch = Array.from({ length: 11 }, (_, i) => ({ jsonrpc: "2.0", id: i, method: "ping" }));
  const response = await fetch(`${base}/mcp`, { method: "POST", body: JSON.stringify(batch), headers: { "Content-Type": "application/json" } });
  assert.equal(response.status, 400);
});

test("a malformed path is a 400, not a 500", async () => {
  const response = await fetch(`${base}/v1/addresses/%E0%A4%A`, { headers: { Authorization: "Basic eDp5" } });
  assert.equal(response.status, 400);
});
