// Keel's temporary addresses, for use outside the app. The same rules as
// the app (KeelKit/Sources/KeelCore/TempMail.swift, App/Views/TempMailViews.swift):
// an address is a Stalwart masked address with an expiry and the description
// "临时邮箱"; its mail is filed out of the inbox into a folder of that name;
// discarding one takes its mail to the trash with it.

import { randomInt } from "node:crypto";
import { ApiError, MAIL, CORE, STALWART, jmapDate } from "./jmap.js";
import { findCode, htmlToText } from "./code.js";

export const MARKER = "临时邮箱";
export const FOLDER = "临时邮箱";
export const MIN_MINUTES = 1;
export const MAX_MINUTES = 1440;
export const DEFAULT_MINUTES = 15;

const ADMIN = [CORE, MAIL, STALWART];
const MASKED_PROPERTIES = ["id", "email", "description", "enable", "createdAt", "expiresAt"];
const LIST_PROPERTIES = ["id", "threadId", "mailboxIds", "keywords", "receivedAt", "from", "to", "cc", "bcc", "subject", "preview", "hasAttachment"];
/** How many mails since an address was made are looked through for its own. */
const SCAN = 500;
/** Expired this long ago: nothing more arrives, so it is cleared away. */
const CLEAR_AFTER = 60 * 60_000;

const adjectives = [
  "calm", "quiet", "brave", "lucky", "sunny", "misty", "swift", "merry", "gentle", "silver",
  "amber", "cozy", "rapid", "bold", "witty", "snowy", "rainy", "jolly", "noble", "mellow",
];
const animals = [
  "otter", "panda", "fox", "koala", "heron", "lynx", "finch", "tiger", "whale", "moose",
  "bison", "crane", "gecko", "lemur", "raven", "seal", "yak", "zebra", "owl", "hare",
];

/** e.g. `calm_otter27`; Stalwart adds its own random part after a dot. */
export function randomPrefix() {
  return `${adjectives[randomInt(adjectives.length)]}_${animals[randomInt(animals.length)]}${randomInt(10, 100)}`;
}

export function isOurs(masked) {
  return masked.expiresAt != null && masked.description === MARKER;
}

export function isAddressed(email, address) {
  const wanted = address.toLowerCase();
  return [...(email.to ?? []), ...(email.cc ?? []), ...(email.bcc ?? [])].some(
    (recipient) => recipient.email?.toLowerCase() === wanted,
  );
}

export function newer(receivedAt, from) {
  const at = new Date(receivedAt).getTime();
  const ms = from.getTime();
  return ms % 1000 === 0 ? at > ms : at >= ms - (ms % 1000);
}

function since(address) {
  if (address.createdAt) return new Date(address.createdAt);
  return new Date(new Date(address.expiresAt).getTime() - 86_400_000);
}

function addressView(masked, now = Date.now()) {
  return {
    id: masked.id,
    email: masked.email,
    createdAt: masked.createdAt ?? null,
    expiresAt: masked.expiresAt,
    expired: new Date(masked.expiresAt).getTime() <= now,
  };
}

function person(list) {
  return (list ?? []).map(({ name, email }) => (name ? { name, email } : { email }));
}

function messageView(email, extra = {}) {
  return {
    id: email.id,
    receivedAt: email.receivedAt,
    from: person(email.from),
    to: person(email.to),
    subject: email.subject ?? "",
    preview: email.preview ?? "",
    hasAttachment: Boolean(email.hasAttachment),
    code: findCode(email.subject, email.preview),
    ...extra,
  };
}

/** Waits for a code at most this many at once; more get 429 (#73). */
const MAX_WAITING = 32;
let waiting = 0;

/** A pause that ends early when the caller goes away. */
function sleep(ms, signal) {
  return new Promise((resolve) => {
    if (signal?.aborted) return resolve();
    const timer = setTimeout(done, Math.max(0, ms));
    function done() {
      clearTimeout(timer);
      signal?.removeEventListener("abort", done);
      resolve();
    }
    signal?.addEventListener("abort", done, { once: true });
  });
}

function chunks(list, size) {
  const out = [];
  for (let i = 0; i < list.length; i += size) out.push(list.slice(i, i + size));
  return out;
}

export class TempMail {
  /** @param {import("./jmap.js").JMAPClient} client */
  constructor(client) {
    this.client = client;
  }

  // MARK: Addresses

  async allMasked() {
    const [result] = await this.client.call(
      [["x:MaskedEmail/get", { ids: null, properties: MASKED_PROPERTIES }]],
      ADMIN,
    );
    return result.list.map((masked) => ({ ...masked, enable: masked.enable ?? true }));
  }

  /** Keel's temporary addresses that take mail, newest first. Only reads. */
  async addresses({ includeExpired = true } = {}) {
    const all = await this.allMasked();
    const now = Date.now();
    return all
      .filter((m) => isOurs(m) && m.enable)
      .map((m) => addressView(m, now))
      .filter((a) => includeExpired || !a.expired)
      .sort((a, b) => (b.createdAt ?? "").localeCompare(a.createdAt ?? ""));
  }

  /** One of Keel's temporary addresses, by id or by the address itself. */
  async address(idOrEmail, { includeDisabled = false } = {}) {
    const wanted = String(idOrEmail ?? "").trim();
    if (!wanted) throw new ApiError(400, "invalidArguments", "缺少地址（id 或邮箱地址）");
    const lower = wanted.toLowerCase();
    const list = includeDisabled
      ? (await this.allMasked()).filter((m) => isOurs(m)).map((m) => addressView(m))
      : await this.addresses();
    const found = list.find((a) => a.id === wanted || a.email?.toLowerCase() === lower);
    if (!found) throw new ApiError(404, "addressNotFound", `没有这个临时邮箱：${wanted}`);
    return found;
  }

  /**
   * Those expired over an hour ago are cleared away, with their mail, as the
   * app does: nothing more arrives, and each still counts against the limit.
   * Done when an address is made, never on a read.
   */
  async tidy() {
    const now = Date.now();
    const due = (await this.allMasked()).filter((m) => isOurs(m) && new Date(m.expiresAt).getTime() < now - CLEAR_AFTER);
    if (!due.length) return;
    try {
      await this.trashMail(due);
      await this.destroyMasked(due.map((m) => m.id));
    } catch {
      // Left for the next time.
    }
  }

  async create({ minutes = DEFAULT_MINUTES } = {}) {
    // A number, or digits (from a query string): not `true`, "", or null,
    // which Number() would take for 1 or 0 (#73).
    const value = typeof minutes === "number" || /^\d+$/.test(String(minutes)) ? Number(minutes) : NaN;
    if (typeof minutes === "boolean" || !Number.isInteger(value) || value < MIN_MINUTES || value > MAX_MINUTES) {
      throw new ApiError(400, "invalidArguments", `有效期是 ${MIN_MINUTES} 到 ${MAX_MINUTES} 分钟的整数`);
    }
    await this.tidy();
    const make = async () => {
      const expiresAt = jmapDate(new Date(Date.now() + value * 60_000));
      const [result] = await this.client.call(
        [["x:MaskedEmail/set", {
          create: { masked: { emailPrefix: randomPrefix(), description: MARKER, expiresAt } },
        }]],
        ADMIN,
      );
      const created = result.created?.masked;
      if (created?.id) return { id: created.id, email: created.email, expiresAt };
      return { error: result.notCreated?.masked ?? { type: "notCreated" } };
    };
    let made = await make();
    if (made.error?.type === "overQuota") {
      // Expired ones still count against the limit, even those not an hour
      // old yet: clear them all, then try once more.
      await this.clearExpired();
      made = await make();
    }
    if (made.error) {
      if (made.error.type === "overQuota") {
        throw new ApiError(409, "overQuota", "隐藏地址数量到上限了：先作废一个临时邮箱，或请管理员调高上限", made.error);
      }
      throw new ApiError(502, "notCreated", `Stalwart 没有建成地址：${made.error.type}${made.error.description ? `（${made.error.description}）` : ""}`, made.error);
    }
    let email = made.email;
    let createdAt = jmapDate(new Date());
    if (!email) {
      const listed = (await this.allMasked()).find((m) => m.id === made.id);
      email = listed?.email;
      createdAt = listed?.createdAt ?? createdAt;
    }
    return addressView({ id: made.id, email, createdAt, expiresAt: made.expiresAt });
  }

  async clearExpired() {
    const now = Date.now();
    const expired = (await this.allMasked()).filter((m) => isOurs(m) && new Date(m.expiresAt).getTime() <= now);
    if (!expired.length) return;
    await this.trashMail(expired);
    await this.destroyMasked(expired.map((m) => m.id));
  }

  /** Turned off first so nothing more arrives, its mail to the trash, then gone. */
  async discard(idOrEmail) {
    // One left switched off by a discard that failed half way is found too,
    // so asking again finishes it (#73).
    const address = await this.address(idOrEmail, { includeDisabled: true });
    await this.setEnabled(address.id, false);
    try {
      await this.trashMail([address]);
      await this.destroyMasked([address.id]);
    } catch (error) {
      await this.setEnabled(address.id, true).catch(() => {});
      throw error;
    }
    return { id: address.id, email: address.email, discarded: true };
  }

  async setEnabled(id, enable) {
    const [result] = await this.client.call([["x:MaskedEmail/set", { update: { [id]: { enable } } }]], ADMIN);
    const error = result.notUpdated?.[id];
    if (error) throw new ApiError(502, "notUpdated", `Stalwart 没有改成：${error.type}`, error);
  }

  async destroyMasked(ids) {
    const [result] = await this.client.call([["x:MaskedEmail/set", { destroy: ids }]], ADMIN);
    const failed = Object.entries(result.notDestroyed ?? {}).filter(([, e]) => e.type !== "notFound");
    if (failed.length) throw new ApiError(502, "notDestroyed", `Stalwart 没有删掉地址：${failed[0][1].type}`, failed[0][1]);
  }

  // MARK: Mail

  async mailboxes() {
    const [result] = await this.client.call([["Mailbox/get", { ids: null, properties: ["id", "name", "role", "parentId"] }]]);
    return result.list;
  }

  /**
   * Mail sent to the addresses since `from`, newest first, matched here on
   * the recipients: Stalwart's index of them lags behind delivery. Not what
   * is in the trash.
   */
  async mailTo(addresses, from, { scan = SCAN } = {}) {
    if (!addresses.length) return [];
    const boxes = await this.mailboxes();
    const trash = boxes.find((b) => b.role === "trash")?.id;
    // Only mail that came in: a draft or the sent copy of a reply from the
    // address is not its mail, and clearing it away must not take them.
    const outgoing = boxes.filter((b) => b.role === "drafts" || b.role === "sent").map((b) => b.id);
    const wanted = addresses.map((a) => a.email);
    // One Email/get per page: within what the server takes in a get.
    const pageSize = Math.max(1, Math.min(100, await this.client.limit("maxObjectsInGet", 500)));
    const found = [];
    // A minute's grace for the server's clock and this one disagreeing.
    const after = jmapDate(new Date(from.getTime() - 60_000));
    for (let position = 0; position < scan; position += pageSize) {
      const [query, get] = await this.client.call([
        ["Email/query", {
          filter: { after },
          sort: [{ property: "receivedAt", isAscending: false }],
          position,
          limit: pageSize,
        }],
        ["Email/get", { "#ids": { resultOf: "0", name: "Email/query", path: "/ids" }, properties: LIST_PROPERTIES }],
      ]);
      const byId = new Map(get.list.map((e) => [e.id, e]));
      for (const id of query.ids) {
        const email = byId.get(id);
        if (!email) continue;
        if (trash && email.mailboxIds?.[trash]) continue;
        if (email.keywords?.$draft || outgoing.some((box) => email.mailboxIds?.[box])) continue;
        if (wanted.some((address) => isAddressed(email, address))) found.push(email);
      }
      if (query.ids.length < pageSize) break;
    }
    await this.fileAway(found, boxes).catch(() => {});
    return found;
  }

  /** Out of the inbox into the "临时邮箱" folder, as the app does. */
  async fileAway(found, boxes) {
    const inbox = boxes.find((b) => b.role === "inbox")?.id;
    const ids = found.filter((e) => inbox && e.mailboxIds?.[inbox]).map((e) => e.id);
    if (!ids.length) return;
    const folder = await this.folder(boxes);
    const size = await this.client.limit("maxObjectsInSet", 500);
    for (const part of chunks(ids, size)) {
      const update = Object.fromEntries(part.map((id) => [id, { [`mailboxIds/${inbox}`]: null, [`mailboxIds/${folder}`]: true }]));
      await this.client.call([["Email/set", { update }]]);
    }
    for (const email of found) {
      if (!ids.includes(email.id)) continue;
      delete email.mailboxIds[inbox];
      email.mailboxIds[folder] = true;
    }
  }

  async folder(boxes) {
    const find = (list) => list.find((b) => b.role == null && b.parentId == null && b.name === FOLDER)?.id;
    const found = find(boxes);
    if (found) return found;
    const [result] = await this.client.call([["Mailbox/set", { create: { temporary: { name: FOLDER, parentId: null } } }]]);
    if (result.created?.temporary?.id) return result.created.temporary.id;
    // Made by the app meanwhile.
    const again = find(await this.mailboxes());
    if (again) return again;
    throw new ApiError(502, "notCreated", "建不了“临时邮箱”文件夹");
  }

  async trashMail(addresses) {
    if (!addresses.length) return;
    const from = new Date(Math.min(...addresses.map((a) => since(a).getTime())));
    // Not a mail also sent to an address still in use: it stays there.
    const going = new Set(addresses.map((a) => a.id));
    const staying = (await this.addresses({ includeExpired: false })).filter((a) => !going.has(a.id)).map((a) => a.email);
    const theirs = (await this.mailTo(addresses, from, { scan: Number.MAX_SAFE_INTEGER }))
      .filter((email) => !staying.some((address) => isAddressed(email, address)));
    if (!theirs.length) return;
    const trash = (await this.mailboxes()).find((b) => b.role === "trash")?.id;
    if (!trash) throw new ApiError(502, "missingMailbox", "找不到废纸篓");
    const size = await this.client.limit("maxObjectsInSet", 500);
    for (const part of chunks(theirs, size)) {
      const update = Object.fromEntries(part.map((e) => [e.id, { mailboxIds: { [trash]: true } }]));
      const [result] = await this.client.call([["Email/set", { update }]]);
      // Left outside the trash, the mail would outlive its address, and
      // nothing here finds it again: the address stays until it moves.
      const failed = Object.entries(result.notUpdated ?? {}).filter(([, e]) => e.type !== "notFound");
      if (failed.length) {
        throw new ApiError(502, "notUpdated", `有 ${failed.length} 封信没能移进废纸篓：${failed[0][1].type}`, failed[0][1]);
      }
    }
  }

  /** The mail an address got, newest first, each with the code found in its subject or preview. */
  async messages(idOrEmail, { after } = {}) {
    const address = await this.address(idOrEmail);
    const from = after ? new Date(after) : since(address);
    if (Number.isNaN(from.getTime())) throw new ApiError(400, "invalidArguments", "since 不是有效的时间（用 ISO 8601）");
    const found = await this.mailTo([address], from);
    return {
      address,
      // Stalwart keeps whole seconds: a `since` with milliseconds counts
      // from the start of its second, or mail that came in that second is
      // missed (#73).
      messages: found
        .filter((e) => !after || newer(e.receivedAt, from))
        .map((e) => messageView(e)),
    };
  }

  /** One mail with its text, if it was sent to one of the temporary addresses. */
  async message(id) {
    if (!id) throw new ApiError(400, "invalidArguments", "缺少邮件 id");
    const [result] = await this.client.call([["Email/get", {
      ids: [String(id)],
      properties: [...LIST_PROPERTIES, "textBody", "htmlBody", "bodyValues", "attachments"],
      fetchTextBodyValues: true,
      fetchHTMLBodyValues: true,
      maxBodyValueBytes: 256 * 1024,
    }]]);
    let email = result.list[0];
    // Deleted (in the trash) is gone from here too, as in the lists.
    if (email) {
      const trash = (await this.mailboxes()).find((b) => b.role === "trash")?.id;
      if (trash && email.mailboxIds?.[trash]) email = undefined;
    }
    const addresses = email ? await this.addresses() : [];
    const address = email && addresses.find((a) => isAddressed(email, a.email));
    // Only the temporary addresses' mail: the rest of the account is not this API's.
    if (!email || !address) throw new ApiError(404, "messageNotFound", `临时邮箱里没有这封信：${id}`);
    const text = (parts) =>
      (parts ?? [])
        .map((part) => email.bodyValues?.[part.partId]?.value)
        .filter((value) => value != null)
        .join("\n");
    const plain = text(email.textBody?.filter((p) => p.type === "text/plain"));
    const html = text(email.htmlBody?.filter((p) => p.type === "text/html"));
    const htmlText = html ? htmlToText(html) : "";
    const body = plain || htmlText;
    return messageView(email, {
      address: address.email,
      // The plain part may only say "open the HTML": look in both.
      code: findCode(email.subject, plain) ?? findCode(email.subject, htmlText) ?? findCode(email.subject, email.preview),
      text: body,
      html: html || null,
      attachments: (email.attachments ?? []).map(({ name, type, size }) => ({ name: name ?? null, type, size })),
    });
  }

  /**
   * Waits up to `timeout` seconds for a code sent to the address after
   * `since` (when it was made, unless given) and returns the newest one, or
   * `{ code: null }` when none came.
   */
  async waitForCode(idOrEmail, { timeout = 60, since: after, interval = 3000, signal } = {}) {
    const seconds = Number(timeout);
    if (!Number.isFinite(seconds) || seconds < 0 || seconds > 300) {
      throw new ApiError(400, "invalidArguments", "等待时间是 0 到 300 秒");
    }
    if (seconds > 0 && waiting >= MAX_WAITING) {
      throw new ApiError(429, "tooManyWaiting", "同时等验证码的请求太多，稍后再试");
    }
    const deadline = Date.now() + seconds * 1000;
    const looked = new Set();
    if (seconds > 0) waiting += 1;
    try {
      return await this.pollForCode(idOrEmail, { after, interval, signal, deadline, looked });
    } finally {
      if (seconds > 0) waiting -= 1;
    }
  }

  async pollForCode(idOrEmail, { after, interval, signal, deadline, looked }) {
    for (;;) {
      const { address, messages } = await this.messages(idOrEmail, { after });
      for (const message of messages) {
        if (message.code) return { code: message.code, message, address };
        // The preview may cut the code off: read the whole mail, once it
        // has been read; one that failed to load is tried again next time.
        if (looked.has(message.id)) continue;
        // Not read this time is tried again; rejected or held-back
        // credentials stop the wait (#73).
        const full = await this.message(message.id).catch((error) => {
          if (error instanceof ApiError && [401, 403, 429].includes(error.status)) throw error;
          return null;
        });
        if (full) looked.add(message.id);
        if (full?.code) return { code: full.code, message: { ...message, code: full.code }, address };
      }
      if (address.expired || Date.now() + interval > deadline || signal?.aborted) {
        return { code: null, message: null, address };
      }
      await sleep(Math.min(interval, deadline - Date.now()), signal);
    }
  }
}
