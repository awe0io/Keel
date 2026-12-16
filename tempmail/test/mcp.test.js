import { test } from "node:test";
import assert from "node:assert/strict";
import { handleMessage, TOOLS } from "../src/mcp.js";
import { ApiError } from "../src/jmap.js";

test("answers the handshake in the version asked for", async () => {
  const answer = await handleMessage({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-03-26" } });
  assert.equal(answer.result.protocolVersion, "2025-03-26");
  assert.ok(answer.result.capabilities.tools);
  const newest = await handleMessage({ jsonrpc: "2.0", id: 2, method: "initialize", params: { protocolVersion: "2099-01-01" } });
  assert.equal(newest.result.protocolVersion, "2025-06-18");
  assert.equal(await handleMessage({ jsonrpc: "2.0", method: "notifications/initialized" }), null);
});

test("lists every tool without its code", async () => {
  const answer = await handleMessage({ jsonrpc: "2.0", id: 1, method: "tools/list" });
  assert.deepEqual(answer.result.tools.map((t) => t.name), TOOLS.map((t) => t.name));
  for (const tool of answer.result.tools) {
    assert.equal(tool.run, undefined);
    assert.equal(tool.inputSchema.type, "object");
  }
});

test("a failing tool says why, and rejected credentials go to the transport", async () => {
  const failing = { create: async () => { throw new ApiError(409, "overQuota", "满了"); } };
  const answer = await handleMessage(
    { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "create_temp_address", arguments: {} } },
    { openMail: () => failing },
  );
  assert.equal(answer.result.isError, true);
  assert.match(answer.result.content[0].text, /overQuota/);
  await assert.rejects(
    handleMessage(
      { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "list_temp_addresses" } },
      { openMail: () => { throw new ApiError(401, "unauthorized", "no"); } },
    ),
    (error) => error.status === 401,
  );
  const unknown = await handleMessage({ jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "nope" } });
  assert.equal(unknown.error.code, -32602);
});

test("null params are taken as none", async () => {
  const hello = await handleMessage({ jsonrpc: "2.0", id: 1, method: "initialize", params: null });
  assert.ok(hello.result.protocolVersion);
  const call = await handleMessage({ jsonrpc: "2.0", id: 2, method: "tools/call", params: null });
  assert.equal(call.error.code, -32602);
});
