import { test } from "node:test";
import assert from "node:assert/strict";
import { SignInGuard } from "../src/jmap.js";

test("credentials Stalwart turned down are not sent again for a while", () => {
  let now = 0;
  const guard = new SignInGuard({ rejectFor: 1000, window: 5000, maxFailures: 3, now: () => now });
  guard.check("a", false);
  guard.fail("a");
  assert.throws(() => guard.check("a", false), (e) => e.status === 401);
  now = 1001;
  guard.check("a", false);
});

test("after a few failures no new credentials are tried", () => {
  let now = 0;
  const guard = new SignInGuard({ rejectFor: 10, window: 5000, maxFailures: 3, now: () => now });
  for (const key of ["a", "b", "c"]) guard.fail(key);
  now = 100;
  assert.throws(() => guard.check("d", false), (e) => e.status === 429);
  now = 5101;
  guard.check("d", false);
});

test("credentials that signed in before get through a pause", () => {
  let now = 0;
  const guard = new SignInGuard({ rejectFor: 10, window: 5000, maxFailures: 3, now: () => now });
  guard.succeed("mine");
  for (const key of ["a", "b", "c"]) guard.fail(key);
  now = 100;
  assert.throws(() => guard.check("d"), (e) => e.status === 429);
  guard.check("mine");
  // Turned down once, they are strangers again.
  guard.fail("mine");
  assert.throws(() => guard.check("mine"), (e) => e.status === 401);
});
