import { test } from "node:test";
import assert from "node:assert/strict";
import { TempMail, newer } from "../src/tempmail.js";

const offline = {
  call: async () => { throw new Error("no server here"); },
  limit: async (_, fallback) => fallback,
};

test("minutes must be a whole number, not true or empty", async () => {
  const mail = new TempMail(offline);
  for (const minutes of [true, false, "", null, "1.5", "abc", 0.5]) {
    await assert.rejects(mail.create({ minutes }), (error) => error.status === 400, String(minutes));
  }
});

test("since with milliseconds counts from the start of its second", () => {
  const since = new Date("2026-12-16T10:00:00.500Z");
  // Stalwart says 10:00:00 for mail that came in at 10:00:00.700.
  assert.equal(newer("2026-12-16T10:00:00Z", since), true);
  assert.equal(newer("2026-12-16T09:59:59Z", since), false);
  // A whole second (the last mail's own time): only what came after.
  const last = new Date("2026-12-16T10:00:00Z");
  assert.equal(newer("2026-12-16T10:00:00Z", last), false);
  assert.equal(newer("2026-12-16T10:00:01Z", last), true);
});
