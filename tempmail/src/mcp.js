// The temporary mail as MCP tools (JSON-RPC 2.0), shared by the stdio and
// the HTTP transports. Stateless: every request carries what it needs.

import { ApiError } from "./jmap.js";
import { DEFAULT_MINUTES, MAX_MINUTES, MIN_MINUTES } from "./tempmail.js";

export const PROTOCOL_VERSIONS = ["2025-06-18", "2025-03-26", "2024-11-05"];
export const SERVER_INFO = { name: "keel-tempmail", title: "Keel 临时邮箱", version: "1.0.0" };

const INSTRUCTIONS = `临时邮箱：在 Stalwart 邮件服务器上随手建一个会过期的收信地址，拿来注册网站、收验证码。
常见用法：create_temp_address 建地址 → 把地址填进网站 → wait_for_temp_code 等验证码 → 用完 discard_temp_address 作废。
地址用 id 或邮箱地址本身指定都行。`;

const addressArg = {
  type: "string",
  description: "临时邮箱的 id，或邮箱地址本身",
};

export const TOOLS = [
  {
    name: "create_temp_address",
    title: "新建临时邮箱",
    description: "新建一个会过期的临时收信地址，返回地址和过期时间。过期后不再收信；新建时会把过期超过一小时的临时邮箱连同收到的信一起清掉。",
    inputSchema: {
      type: "object",
      properties: {
        minutes: {
          type: "integer",
          minimum: MIN_MINUTES,
          maximum: MAX_MINUTES,
          description: `有效期，分钟，默认 ${DEFAULT_MINUTES}`,
        },
      },
    },
    // Clears away addresses that expired over an hour ago, with their mail.
    annotations: { readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false },
    run: (mail, args) => mail.create({ minutes: args.minutes ?? DEFAULT_MINUTES }),
  },
  {
    name: "list_temp_addresses",
    title: "列出临时邮箱",
    description: "列出现有的临时邮箱（新的在前），带过期时间和是否已过期。",
    inputSchema: { type: "object", properties: {} },
    annotations: { readOnlyHint: true, openWorldHint: false },
    run: async (mail) => ({ addresses: await mail.addresses() }),
  },
  {
    name: "list_temp_messages",
    title: "看临时邮箱收到的信",
    description: "列出一个临时邮箱收到的信（新的在前），每封带发件人、主题、摘要和识别出的验证码（code，没有为 null）。",
    inputSchema: {
      type: "object",
      properties: {
        address: addressArg,
        since: { type: "string", format: "date-time", description: "只看这个时间之后收到的（ISO 8601）" },
      },
      required: ["address"],
    },
    // Files the mail it finds out of the inbox, as the app does.
    annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false },
    run: (mail, args) => mail.messages(args.address, { after: args.since }),
  },
  {
    name: "read_temp_message",
    title: "读一封临时邮箱的信",
    description: "读一封临时邮箱收到的信的全文（纯文本，HTML 信会转成文本），带识别出的验证码。只能读发给临时邮箱的信。",
    inputSchema: {
      type: "object",
      properties: { message_id: { type: "string", description: "邮件 id（来自 list_temp_messages）" } },
      required: ["message_id"],
    },
    annotations: { readOnlyHint: true, openWorldHint: false },
    run: async (mail, args) => {
      const { html, ...message } = await mail.message(args.message_id);
      return message;
    },
  },
  {
    name: "wait_for_temp_code",
    title: "等验证码",
    description: "等一个临时邮箱收到验证码，收到就返回验证码和那封信；超时返回 code: null。默认从地址建好时算起，要等“重新发送”的新码就把 since 设成点重发之前的时间。",
    inputSchema: {
      type: "object",
      properties: {
        address: addressArg,
        timeout_seconds: { type: "integer", minimum: 0, maximum: 300, description: "最多等多少秒，默认 60" },
        since: { type: "string", format: "date-time", description: "只认这个时间之后收到的信（ISO 8601）" },
      },
      required: ["address"],
    },
    // Files the mail it finds out of the inbox, as the app does.
    annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: true },
    run: (mail, args, { signal }) =>
      mail.waitForCode(args.address, { timeout: args.timeout_seconds ?? 60, since: args.since, signal }),
  },
  {
    name: "discard_temp_address",
    title: "作废临时邮箱",
    description: "马上作废一个临时邮箱：不再收信，它收到的信移进废纸篓。",
    inputSchema: { type: "object", properties: { address: addressArg }, required: ["address"] },
    annotations: { readOnlyHint: false, destructiveHint: true, idempotentHint: true, openWorldHint: false },
    run: (mail, args) => mail.discard(args.address),
  },
];

const toolsByName = new Map(TOOLS.map((tool) => [tool.name, tool]));

function listing() {
  return TOOLS.map(({ run, ...tool }) => tool);
}

const rpcError = (id, code, message, data) => ({ jsonrpc: "2.0", id: id ?? null, error: { code, message, ...(data ? { data } : {}) } });
const rpcResult = (id, result) => ({ jsonrpc: "2.0", id, result });

/**
 * Answers one JSON-RPC message; null for a notification.
 * `openMail` gives the TempMail for this caller, or throws ApiError (401…).
 */
export async function handleMessage(message, { openMail, signal } = {}) {
  if (!message || typeof message !== "object" || message.jsonrpc !== "2.0" || typeof message.method !== "string") {
    return rpcError(message?.id, -32600, "Invalid Request");
  }
  const { id, method } = message;
  // `null` or not an object: taken as none, not a crash (#73).
  const params = message.params && typeof message.params === "object" ? message.params : {};
  const isNotification = id === undefined;
  try {
    let result;
    switch (method) {
      case "initialize": {
        const asked = params.protocolVersion;
        result = {
          protocolVersion: PROTOCOL_VERSIONS.includes(asked) ? asked : PROTOCOL_VERSIONS[0],
          capabilities: { tools: { listChanged: false } },
          serverInfo: SERVER_INFO,
          instructions: INSTRUCTIONS,
        };
        break;
      }
      case "ping":
        result = {};
        break;
      case "tools/list":
        result = { tools: listing() };
        break;
      case "tools/call": {
        const tool = toolsByName.get(params.name);
        if (!tool) return rpcError(id, -32602, `Unknown tool: ${params.name}`);
        const args = params.arguments && typeof params.arguments === "object" ? params.arguments : {};
        result = await callTool(tool, args, { openMail, signal });
        break;
      }
      default:
        if (method.startsWith("notifications/")) return null;
        return isNotification ? null : rpcError(id, -32601, `Method not found: ${method}`);
    }
    return isNotification ? null : rpcResult(id, result);
  } catch (error) {
    // Rejected or held-back credentials are the transport's to answer
    // (HTTP 401 / 429), so the client can sign in again.
    if (error instanceof ApiError && (error.status === 401 || error.status === 429)) throw error;
    if (isNotification) return null;
    return rpcError(id, -32603, error.message ?? "Internal error");
  }
}

async function callTool(tool, args, { openMail, signal }) {
  try {
    const mail = await openMail();
    const output = await tool.run(mail, args, { signal });
    return {
      content: [{ type: "text", text: JSON.stringify(output, null, 2) }],
      structuredContent: output,
    };
  } catch (error) {
    // Rejected credentials end the call: the transport answers 401 so the
    // client signs in again, instead of a tool error it can't act on.
    if (error instanceof ApiError && (error.status === 401 || error.status === 429)) throw error;
    const text = error instanceof ApiError ? `${error.code}: ${error.message}` : `error: ${error.message}`;
    return { content: [{ type: "text", text }], isError: true };
  }
}
