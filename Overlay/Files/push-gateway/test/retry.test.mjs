// retry.test.mjs (this fork's overlay): Overlay/Patches/0017-fixes.patch

import assert from "node:assert/strict";
import { generateKeyPairSync } from "node:crypto";
import { test } from "node:test";
import { forgetProviderToken } from "../src/apns.js";
import gateway, { ENVIRONMENTS, Undelivered, notify } from "../src/index.js";

const pem = generateKeyPairSync("ec", { namedCurve: "P-256" })
  .privateKey.export({ type: "pkcs8", format: "pem" });
const env = { APNS_TEAM_ID: "T", APNS_TOPIC: "t", APNS_PRODUCTION_KEY_ID: "K", APNS_PRODUCTION_PRIVATE_KEY: pem };
const app_id = Object.keys(ENVIRONMENTS).find((id) => ENVIRONMENTS[id].secrets === "APNS_PRODUCTION");
const device = (letter) => ({ app_id, pushkey: letter.repeat(64) });
const message = (...devices) => ({ event_id: "$e", room_id: "!r", devices });
const now = async () => {};

test("a busy Apple is asked again", async () => {
  forgetProviderToken();
  const answers = [{ ok: false, status: 503 }, { ok: false, status: 403, reason: "ExpiredProviderToken" }, { ok: true }];
  let count = 0;
  assert.deepEqual(await notify(message(device("a")), env, async () => answers[count++], now), []);
  assert.equal(count, 3);
});

test("a lasting refusal is not repeated", async () => {
  let count = 0;
  await notify(message(device("a")), env, async () => { count += 1; return { ok: false, status: 400, reason: "PayloadTooLarge" }; }, now);
  assert.equal(count, 1);
});

test("the homeserver is asked to try again only when nothing was delivered", async () => {
  const down = async () => { throw new TypeError("fetch failed"); };
  await assert.rejects(notify(message(device("a")), env, down, now), Undelivered);
  // A device that is gone is named on the next try; the other must not be lost.
  const gone = async ({ deviceToken }) => (deviceToken[0] === "a" ? { ok: false, status: 410, gone: true } : { ok: false, status: 503 });
  await assert.rejects(notify(message(device("a"), device("b")), env, gone, now), Undelivered);
  const half = async ({ deviceToken }) => (deviceToken[0] === "a" ? { ok: true } : { ok: false, status: 500 });
  assert.deepEqual(await notify(message(device("a"), device("b")), env, half, now), []);
});

test("too many devices are refused, not dropped", async () => {
  const response = await gateway.fetch(new Request("https://x/_matrix/push/v1/notify", {
    method: "POST", body: JSON.stringify({ notification: message(...Array(21).fill(device("a"))) }),
  }), env);
  assert.equal(response.status, 413);
});
