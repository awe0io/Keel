// The HTTP side: a small REST API under /v1 and MCP (Streamable HTTP,
// stateless) at /mcp. Every request signs in to Stalwart with the caller's
// own credentials; this service keeps none of its own unless given a fixed
// API token (KEEL_API_TOKEN) for one account.

import { createServer } from "node:http";
import { timingSafeEqual } from "node:crypto";
import { ApiError, JMAPClient, SignInGuard } from "./jmap.js";
import { TempMail } from "./tempmail.js";
import { handleMessage, SERVER_INFO } from "./mcp.js";

const MAX_BODY = 1024 * 1024;
/** Calls in one MCP batch: each may wait minutes for a code. */
const MAX_BATCH = 10;

export function basic(user, password) {
  return `Basic ${Buffer.from(`${user}:${password}`).toString("base64")}`;
}

function same(a, b) {
  const x = Buffer.from(a);
  const y = Buffer.from(b);
  return x.length === y.length && timingSafeEqual(x, y);
}

/**
 * @param {{ stalwartUrl: string, apiToken?: string, user?: string, password?: string, allowedOrigins?: string[], fetch?: typeof fetch }} config
 */
export function createApp(config) {
  const guard = new SignInGuard();
  const allowedOrigins = new Set((config.allowedOrigins ?? []).map((origin) => origin.replace(/\/+$/, "").toLowerCase()));

  /** The Authorization header to sign in to Stalwart with, or null. */
  function authorizationFor(request) {
    const header = request.headers.authorization?.trim();
    if (!header) return null;
    if (config.apiToken) {
      // With a fixed token the service is that one account's: anything
      // else is turned down here, never tried on Stalwart, so strangers
      // can't spend the sign-in failures the service's address may have.
      const match = /^Bearer\s+(.+)$/i.exec(header);
      return match && same(match[1].trim(), config.apiToken) ? basic(config.user, config.password) : null;
    }
    if (/^(Basic|Bearer)\s+\S+/i.test(header)) return header;
    return null;
  }

  function openMail(request) {
    const authorization = authorizationFor(request);
    if (!authorization) {
      throw config.apiToken
        ? new ApiError(401, "unauthorized", "凭据不对：这台服务只认 Authorization: Bearer <KEEL_API_TOKEN>")
        : new ApiError(401, "unauthorized", "缺少凭据：用 HTTP Basic（账号:应用密码）或 Bearer 令牌");
    }
    return new TempMail(new JMAPClient(config.stalwartUrl, authorization, { guard, fetch: config.fetch }));
  }

  const routes = [
    ["GET", /^\/v1\/addresses$/, (mail, _, query) => mail.addresses({ includeExpired: query.get("expired") !== "false" }).then((addresses) => ({ addresses }))],
    ["POST", /^\/v1\/addresses$/, (mail, _, __, body) => mail.create({ minutes: body?.minutes ?? undefined }), 201],
    ["GET", /^\/v1\/addresses\/([^/]+)$/, (mail, [id]) => mail.address(id)],
    ["DELETE", /^\/v1\/addresses\/([^/]+)$/, (mail, [id]) => mail.discard(id)],
    ["GET", /^\/v1\/addresses\/([^/]+)\/messages$/, (mail, [id], query) => mail.messages(id, { after: query.get("since") ?? undefined })],
    ["GET", /^\/v1\/addresses\/([^/]+)\/code$/, (mail, [id], query, _, signal) =>
      mail.waitForCode(id, { timeout: query.get("wait") ?? 0, since: query.get("since") ?? undefined, signal })],
    ["GET", /^\/v1\/messages\/([^/]+)$/, (mail, [id]) => mail.message(id)],
  ];

  return async function handle(request, response) {
    const url = new URL(request.url, "http://localhost");
    const path = url.pathname.replace(/\/+$/, "") || "/";
    const controller = new AbortController();
    response.on("close", () => controller.abort());

    // Scripts and agents send no Origin. A web page does, and only the
    // ones listed in KEEL_ALLOWED_ORIGINS get in: otherwise any site the
    // user opens could drive a service on localhost (DNS rebinding; MCP's
    // Streamable HTTP asks servers to check it).
    const origin = request.headers.origin;
    if (origin) {
      if (!allowedOrigins.has(origin.replace(/\/+$/, "").toLowerCase())) {
        return send(response, 403, { error: { code: "forbiddenOrigin", message: `不接受来自 ${origin} 的网页请求` } });
      }
      response.setHeader("Access-Control-Allow-Origin", origin);
      response.setHeader("Vary", "Origin");
      response.setHeader("Access-Control-Allow-Headers", "Authorization, Content-Type, Mcp-Session-Id, Mcp-Protocol-Version");
      response.setHeader("Access-Control-Allow-Methods", "GET, POST, DELETE, OPTIONS");
      response.setHeader("Access-Control-Expose-Headers", "WWW-Authenticate");
    }
    if (request.method === "OPTIONS") return send(response, 204);

    try {
      if (path === "/" || path === "/health") {
        return send(response, 200, { ok: true, name: SERVER_INFO.name, version: SERVER_INFO.version });
      }
      if (path === "/mcp") return await mcp(request, response, controller.signal);
      for (const [method, pattern, run, status = 200] of routes) {
        const match = pattern.exec(path);
        if (!match) continue;
        if (request.method !== method) continue;
        // Credentials before the body: a stranger can't hold a connection
        // open by sending one slowly.
        const mail = openMail(request);
        const body = method === "POST" ? await readJSON(request, true) : undefined;
        const params = match.slice(1).map((part) => {
          try {
            return decodeURIComponent(part);
          } catch {
            throw new ApiError(400, "invalidArguments", "地址里的编码不对");
          }
        });
        const result = await run(mail, params, url.searchParams, body, controller.signal);
        return send(response, status, result);
      }
      if (routes.some(([, pattern]) => pattern.test(path))) {
        throw new ApiError(405, "methodNotAllowed", `不支持 ${request.method} ${path}`);
      }
      throw new ApiError(404, "notFound", `没有这个接口：${path}`);
    } catch (error) {
      return sendError(response, error);
    }
  };

  async function mcp(request, response, signal) {
    // Stateless: no server-sent stream to resume, no session to end.
    if (request.method !== "POST") {
      response.setHeader("Allow", "POST");
      return send(response, 405, { jsonrpc: "2.0", id: null, error: { code: -32000, message: "Method not allowed" } });
    }
    let message;
    try {
      message = await readJSON(request, false);
    } catch (error) {
      return send(response, 400, { jsonrpc: "2.0", id: null, error: { code: -32700, message: "Parse error" } });
    }
    // Anything past the handshake needs credentials: a client without
    // them hears 401 before it lists the tools, not in the middle of a call.
    const mailFor = () => openMail(request);
    const batch = Array.isArray(message);
    if (batch && message.length > MAX_BATCH) {
      return send(response, 400, { jsonrpc: "2.0", id: null, error: { code: -32600, message: `一次最多 ${MAX_BATCH} 个调用` } });
    }
    const answers = [];
    for (const one of batch ? message : [message]) {
      if (one?.method && one.method !== "initialize" && !one.method.startsWith("notifications/") && one.method !== "ping") {
        if (!authorizationFor(request)) throw new ApiError(401, "unauthorized", "缺少凭据：用 HTTP Basic（账号:应用密码）或 Bearer 令牌");
      }
      const answer = await handleMessage(one, { openMail: mailFor, signal });
      if (answer) answers.push(answer);
    }
    if (!answers.length) return send(response, 202);
    return send(response, 200, batch ? answers : answers[0]);
  }
}

function send(response, status, body) {
  if (response.headersSent) return response.end();
  if (body === undefined) {
    response.writeHead(status);
    return response.end();
  }
  response.writeHead(status, { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" });
  response.end(JSON.stringify(body));
}

function sendError(response, error) {
  if (!(error instanceof ApiError)) {
    console.error(error);
    error = new ApiError(500, "internal", "服务内部出错");
  }
  if (error.status === 401) response.setHeader("WWW-Authenticate", 'Basic realm="Keel TempMail", Bearer');
  if (error.status === 429) response.setHeader("Retry-After", "600");
  send(response, error.status, { error: { code: error.code, message: error.message } });
}

async function readJSON(request, optional) {
  const chunks = [];
  let size = 0;
  for await (const chunk of request) {
    size += chunk.length;
    if (size > MAX_BODY) throw new ApiError(413, "tooLarge", "请求太大");
    chunks.push(chunk);
  }
  const text = Buffer.concat(chunks).toString("utf8").trim();
  if (!text) {
    if (optional) return undefined;
    throw new ApiError(400, "invalidJSON", "请求体是空的");
  }
  try {
    return JSON.parse(text);
  } catch {
    throw new ApiError(400, "invalidJSON", "请求体不是有效的 JSON");
  }
}

export function serve(config, { port = 8787, host = "127.0.0.1" } = {}) {
  const server = createServer(createApp(config));
  // The whole request (headers and body) has to arrive in this time, so a
  // slow sender can't hold connections. Answering may still take minutes
  // (waiting for a code): that isn't counted.
  server.requestTimeout = 30_000;
  server.headersTimeout = 30_000;
  return new Promise((resolve) => server.listen(port, host, () => resolve(server)));
}
