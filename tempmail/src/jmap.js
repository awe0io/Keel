// A small JMAP client for Stalwart: the session, method calls, and the
// rules in docs/STALWART.md (relative URLs, no retrying rejected credentials).

import { createHash } from "node:crypto";

export const CORE = "urn:ietf:params:jmap:core";
export const MAIL = "urn:ietf:params:jmap:mail";
export const STALWART = "urn:stalwart:jmap";

/** What the API answers with: an HTTP status, a stable code and a message. */
export class ApiError extends Error {
  constructor(status, code, message, details) {
    super(message);
    this.status = status;
    this.code = code;
    this.details = details;
  }
}

export const unauthorized = () => new ApiError(401, "unauthorized", "Stalwart 拒绝了这组凭据：检查账号和应用密码");

/**
 * Stalwart bans an address that keeps failing to sign in, and every client
 * of this service shares its address. So credentials Stalwart turned down
 * are not sent again for a while, and after a few failures in a row no new
 * credentials are tried until things calm down.
 */
export class SignInGuard {
  constructor({ rejectFor = 15 * 60_000, window = 10 * 60_000, maxFailures = 5, now = Date.now } = {}) {
    this.rejectFor = rejectFor;
    this.window = window;
    this.maxFailures = maxFailures;
    this.now = now;
    this.rejected = new Map();
    this.failures = [];
    /** Credentials that signed in, by when: they get through the pause
     * after a burst of failures, which strangers' wrong ones cause. */
    this.signedIn = new Map();
    this.knownFor = 24 * 60 * 60_000;
    this.pruned = 0;
  }

  isKnown(key) {
    const at = this.signedIn.get(key);
    return at !== undefined && at > this.now() - this.knownFor;
  }

  succeed(key) {
    this.signedIn.set(key, this.now());
  }

  /** Drops what has run out, so the maps don't grow without end. */
  prune(now) {
    if (now - this.pruned < 60_000) return;
    this.pruned = now;
    for (const [key, until] of this.rejected) if (until <= now) this.rejected.delete(key);
    for (const [key, at] of this.signedIn) if (at <= now - this.knownFor) this.signedIn.delete(key);
  }

  check(key, known = this.isKnown(key)) {
    const now = this.now();
    this.prune(now);
    const until = this.rejected.get(key);
    if (until && until > now) throw unauthorized();
    if (until) this.rejected.delete(key);
    this.failures = this.failures.filter((at) => at > now - this.window);
    if (!known && this.failures.length >= this.maxFailures) {
      throw new ApiError(429, "tooManyFailures", "最近登录失败太多次，为免 Stalwart 封禁这台服务的地址，先停一会儿再试");
    }
  }

  fail(key) {
    const now = this.now();
    this.signedIn.delete(key);
    this.rejected.set(key, now + this.rejectFor);
    this.failures.push(now);
  }
}

const sessions = new Map();
/** Sign-ins under way, by credentials: callers with the same ones share one. */
const signingIn = new Map();
/** New sign-ins go to Stalwart one at a time, so a failure is counted
 * before the next one is let through: a burst of requests with wrong
 * credentials sends Stalwart one attempt, not one each. Rare: sessions
 * are kept for ten minutes. */
let signInQueue = Promise.resolve();
const SESSION_TTL = 10 * 60_000;

export function credentialKey(authorization) {
  return createHash("sha256").update(authorization).digest("hex");
}

export class JMAPClient {
  /**
   * @param {string} baseUrl Stalwart's address, e.g. https://mail.example.com
   * @param {string} authorization the Authorization header to send it
   */
  constructor(baseUrl, authorization, { guard, fetch: fetchImpl = globalThis.fetch } = {}) {
    this.baseUrl = baseUrl.replace(/\/+$/, "");
    this.authorization = authorization;
    this.key = credentialKey(`${this.baseUrl}\n${authorization}`);
    this.guard = guard;
    this.fetch = fetchImpl;
  }

  /** Stalwart's address may be http only for a server on this machine. */
  sameServer(url) {
    const base = new URL(this.baseUrl);
    const target = new URL(url);
    return target.origin === base.origin;
  }

  async request(url, init = {}) {
    let response;
    // Redirects followed by hand, and only on Stalwart's own origin: the
    // credentials never go to another site or down to plain HTTP (#73).
    for (let hops = 0; ; hops++) {
      try {
        response = await this.fetch(url, {
          ...init,
          headers: { Authorization: this.authorization, Accept: "application/json", ...init.headers },
          redirect: "manual",
        });
      } catch (error) {
        throw new ApiError(502, "serverUnreachable", `连不上 Stalwart：${error.cause?.message ?? error.message}`);
      }
      if (response.status < 300 || response.status >= 400) break;
      const location = response.headers.get("location");
      const next = location ? new URL(location, url).toString() : null;
      if (!next || hops >= 3 || !this.sameServer(next)) {
        throw new ApiError(502, "serverError", `Stalwart 把请求转去了 ${next ?? "别处"}，为了不把凭据带过去，已经停下`);
      }
      url = next;
    }
    if (response.status === 401) {
      sessions.delete(this.key);
      this.guard?.fail(this.key);
      throw unauthorized();
    }
    if (response.status === 403) {
      throw new ApiError(403, "forbidden", "这个账号没有权限做这件事");
    }
    if (!response.ok) {
      const text = await response.text().catch(() => "");
      throw new ApiError(502, "serverError", `Stalwart 返回 ${response.status}：${text.slice(0, 200)}`);
    }
    return response.json();
  }

  async session() {
    const cached = sessions.get(this.key);
    if (cached && cached.at > Date.now() - SESSION_TTL) return cached.session;
    const pending = signingIn.get(this.key);
    if (pending) return pending;
    const attempt = signInQueue.then(() => this.signIn());
    signInQueue = attempt.catch(() => {});
    signingIn.set(this.key, attempt);
    try {
      return await attempt;
    } finally {
      if (signingIn.get(this.key) === attempt) signingIn.delete(this.key);
    }
  }

  async signIn() {
    // Signed in meanwhile, by a request that queued ahead.
    const cached = sessions.get(this.key);
    if (cached && cached.at > Date.now() - SESSION_TTL) return cached.session;
    // Credentials that signed in before (the fixed token's account renewing
    // its session) still get through while strangers' failures pause
    // new ones.
    this.guard?.check(this.key);
    const url = `${this.baseUrl}/jmap/session`;
    const session = await this.request(url);
    // Signed in, but nothing to use: Stalwart says so for a failed login too.
    const accountId = session.primaryAccounts?.[MAIL];
    if (!accountId || !session.accounts?.[accountId]) {
      this.guard?.fail(this.key);
      throw unauthorized();
    }
    session.accountId = accountId;
    session.resolvedApiUrl = new URL(session.apiUrl, url).toString();
    // The API on another site or on plain HTTP would get the credentials.
    if (!this.sameServer(session.resolvedApiUrl)) {
      throw new ApiError(502, "serverError", `Stalwart 的会话把 API 放在 ${session.resolvedApiUrl}，不是 ${this.baseUrl}，为了不把凭据带过去，已经停下`);
    }
    session.hasStalwart = Boolean(session.accounts[accountId].accountCapabilities?.[STALWART]);
    // Old ones go as new ones come, so the map doesn't keep every caller
    // that ever signed in (#73).
    const stale = Date.now() - SESSION_TTL;
    for (const [key, entry] of sessions) if (entry.at <= stale) sessions.delete(key);
    sessions.set(this.key, { session, at: Date.now() });
    this.guard?.succeed(this.key);
    return session;
  }

  get accountId() {
    return sessions.get(this.key)?.session.accountId;
  }

  /**
   * Sends method calls in one request and returns their answers in order.
   * `calls` is [[name, args]]; `accountId` is filled in when left out.
   */
  async call(calls, using = [CORE, MAIL]) {
    const session = await this.session();
    if (using.includes(STALWART) && !session.hasStalwart) {
      throw new ApiError(403, "forbidden", "这个账号不能管理隐藏地址：登录方式缺少 Stalwart 的完整权限");
    }
    const body = {
      using,
      methodCalls: calls.map(([name, args], i) => [name, { accountId: session.accountId, ...args }, String(i)]),
    };
    const result = await this.request(session.resolvedApiUrl, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body),
    });
    return calls.map((_, i) => {
      const found = result.methodResponses?.find(([, , tag]) => tag === String(i));
      if (!found) throw new ApiError(502, "serverError", "Stalwart 的回应里少了一项");
      const [name, args] = found;
      if (name === "error") {
        throw new ApiError(502, "jmapError", `Stalwart 报错：${args.type}${args.description ? `（${args.description}）` : ""}`, args);
      }
      return args;
    });
  }

  async one(name, args, using) {
    return (await this.call([[name, args]], using))[0];
  }

  /** Per the session's core limits. */
  async limit(name, fallback) {
    const session = await this.session();
    return session.capabilities?.[CORE]?.[name] ?? fallback;
  }
}

/** UTC, to the second, as Stalwart writes it. */
export function jmapDate(date) {
  return date.toISOString().replace(/\.\d{3}Z$/, "Z");
}
