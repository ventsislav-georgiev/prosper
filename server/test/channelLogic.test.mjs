import { test } from "node:test";
import assert from "node:assert/strict";
import {
  parseSendRequest,
  parsePostRequest,
  parseEnroll,
  parsePull,
  parseFeedQuery,
  relayCanonical,
  sha256Hex,
  downDecision,
  macDecision,
  alertText,
  channelAlertPayload,
  envelope,
  textOk,
  MAX_TEXT_BYTES,
  FEED_MAX,
  FEED_DEFAULT,
} from "../src/channelLogic.mjs";

const MAC = "a".repeat(64);
const CID = "3f2504e0-4f89-41d3-9a0c-0305e82c3301";
const MID = "m_" + "0".repeat(32);
const send = (body, extra = {}) => ({ mac_id: MAC, client_id: CID, body_json: JSON.stringify({ origin_ts: 1, ...body }), ...extra });
const post = (kind, body, extra = {}) => ({ mac_id: MAC, kind, client_id: CID, body_json: JSON.stringify({ origin_ts: 1, ...body }), ...extra });

test("logic: a send body takes text 1..8000 UTF-8 bytes, LF and tab only, an optional session and set_default", () => {
  assert.deepEqual(parseSendRequest(send({ text: "hi\n\tthere" })).value, {
    mac_id: MAC,
    kind: "send",
    client_id: CID,
    body_json: JSON.stringify({ origin_ts: 1, text: "hi\n\tthere" }),
    ref: null,
  });
  assert.equal(parseSendRequest(send({ text: "" })).error, "invalid_text");
  assert.equal(parseSendRequest(send({ text: "a\u0007b" })).error, "invalid_text");
  assert.equal(parseSendRequest(send({ text: "a‮b" })).error, "invalid_text", "a bidi override is hidden text");
  assert.equal(parseSendRequest(send({ text: "é".repeat(MAX_TEXT_BYTES / 2) })).error, undefined, "8000 bytes is the cap");
  assert.equal(parseSendRequest(send({ text: "é".repeat(MAX_TEXT_BYTES / 2) + "x" })).error, "text_too_long");
  assert.equal(parseSendRequest(send({ text: "x", session: "s".repeat(129) })).error, "invalid_body");
  assert.equal(parseSendRequest(send({ text: "x", session: "api" })).error, undefined);
  assert.equal(parseSendRequest(send({ text: "x", set_default: "yes" })).error, "invalid_body");
  assert.equal(parseSendRequest(send({ text: "x" }, { kind: "receipt" })).error, "invalid_body", "an up kind is not a send");
  assert.equal(parseSendRequest(send({}, { kind: "list_request" })).value.kind, "list_request");
  assert.equal(parseSendRequest({ ...send({ text: "x" }), client_id: "nope" }).error, "invalid_body");
  assert.equal(parseSendRequest({ ...send({ text: "x" }), mac_id: "../x" }).error, "invalid_body");
  assert.equal(parseSendRequest({ ...send({ text: "x" }), body_json: "[]" }).error, "invalid_body");
  assert.equal(parseSendRequest({ ...send({ text: "x" }), body_json: JSON.stringify({ text: "x" }) }).error, "invalid_body", "origin_ts required");
  assert.equal(parseSendRequest(null).error, "invalid_body");
  assert.equal(parseSendRequest({ ...send({ text: "x" }), client_id: CID.toUpperCase() }).value.client_id, CID, "client_id is lowercased");
});

test("logic: up bodies: receipt and prompt name `for`, a reply may name `to`, no expired status", () => {
  assert.equal(parsePostRequest(post("receipt", { for: MID, status: "delivered", via: "say" })).value.ref, MID);
  assert.equal(parsePostRequest(post("receipt", { for: MID, status: "expired" })).error, "invalid_body", "ruling OQ-2772");
  assert.equal(parsePostRequest(post("receipt", { status: "delivered" })).error, "invalid_body");
  assert.equal(parsePostRequest(post("receipt", { for: MID, status: "not_delivered", detail: "d".repeat(501) })).error, "invalid_body");
  const r = { session: { name: "api", title: "API" }, unprompted: false };
  assert.equal(parsePostRequest(post("reply", { ...r, to: MID, text: "pong" })).value.ref, MID);
  assert.equal(parsePostRequest(post("reply", { ...r, unprompted: true, text: "hi" })).value.ref, null);
  assert.equal(parsePostRequest(post("reply", { ...r, text: "x".repeat(MAX_TEXT_BYTES + 1) })).error, "text_too_long");
  assert.equal(parsePostRequest(post("reply", { ...r, text: "a\u0000" })).error, "invalid_text");
  assert.equal(parsePostRequest(post("prompt", { for: MID, session: r.session, hidden: false, question: "Q?" })).value.ref, MID);
  assert.equal(parsePostRequest(post("prompt", { session: r.session, hidden: false })).error, "invalid_body");
  const rows = (n) => Array.from({ length: n }, (_, i) => ({ name: `s${i}`, title: "t", state: "idle" }));
  assert.equal(parsePostRequest(post("sessions", { sessions: rows(50) })).error, undefined);
  assert.equal(parsePostRequest(post("sessions", { sessions: rows(51) })).error, "invalid_body");
  assert.equal(parsePostRequest(post("send", { text: "x" })).error, "invalid_body", "a down kind is not a post");
  assert.equal(parsePostRequest({ ...post("reply", { ...r, text: "x" }), kind: undefined }).error, "invalid_body", "no default kind");
});

test("logic: a signin body is {for, origin_ts} and nothing else, inside body_json and beside it", () => {
  const SID = "si-" + "a2".repeat(13);
  assert.deepEqual(parsePostRequest(post("signin", { for: SID })).value, { mac_id: MAC, kind: "signin", client_id: CID, body_json: JSON.stringify({ origin_ts: 1, for: SID }), ref: null });
  const bad = (r, why) => assert.deepEqual(parsePostRequest(r), { error: "invalid_body" }, why);
  for (const key of ["address", "url", "code", "target", "tool", "session", "sessions", "title", "text", "host", "id", "to", "x", "", "__proto__"]) {
    // Written as text: a literal __proto__ key would set the prototype, JSON.parse makes it a real key.
    for (const v of ['"a"', "null", "1"]) {
      bad(post("signin", {}, { body_json: `{"for":"${SID}","origin_ts":1,${JSON.stringify(key)}:${v}}` }), `body key ${key}`);
    }
    if (key !== "__proto__") bad(post("signin", { for: SID }, { [key]: "a" }), `outer key ${key}`);
  }
  bad(post("signin", {}), "no id");
  const wrong = [null, 1, "", "si-", SID.slice(0, -1), SID + "a", SID + "\n", " " + SID, SID.toUpperCase(), "si-" + "a".repeat(5000), "a".repeat(29), "si-" + "a.".repeat(13), "si-" + "é".repeat(26), MID, [SID], { id: SID }];
  for (const id of wrong) bad(post("signin", { for: id }), `id ${String(id).slice(0, 40)}`);
  for (const ts of [undefined, null, "1", 1.5, 1e300]) bad(post("signin", { for: SID, origin_ts: ts }), `origin_ts ${ts}`);
  assert.equal(parseSendRequest(post("signin", { for: SID })).error, "invalid_body", "a phone cannot send one");
});

test("logic: enroll, pull and feed query rules", () => {
  assert.deepEqual(parseEnroll({ mac_id: MAC, enabled: true }).value, { mac_id: MAC, enabled: true, wake_id: null });
  assert.equal(parseEnroll({ mac_id: MAC, enabled: "1" }).error, "invalid_body");
  assert.equal(parseEnroll({ mac_id: MAC, enabled: true, wake_id: "bad id" }).error, "invalid_wake_id");
  assert.deepEqual(parsePull({ mac_id: MAC }).value, { mac_id: MAC, after: 0 });
  assert.equal(parsePull({ mac_id: MAC, after: -1 }).error, "invalid_body");
  assert.equal(parsePull({ mac_id: MAC, after: 1.5 }).error, "invalid_body");
  assert.deepEqual(parseFeedQuery({ mac_id: MAC }).value, { mac_id: MAC, after_up: 0, after_down: 0, limit: FEED_DEFAULT });
  assert.equal(parseFeedQuery({ mac_id: MAC, limit: "1000" }).value.limit, FEED_MAX);
  assert.equal(parseFeedQuery({ mac_id: MAC, limit: "0" }).value.limit, 1);
  assert.equal(parseFeedQuery({ mac_id: MAC, after_up: "-1" }).error, "invalid_query");
  assert.equal(parseFeedQuery({ mac_id: MAC, after_down: "1e3" }).error, "invalid_query");
  assert.equal(parseFeedQuery({}).error, "invalid_query");
});

test("logic: the relay string is design 4.2's without expires_at, over sha256 of the exact body_json bytes", async () => {
  const m = { email: "alice@example.com", mac_id: MAC, id: MID, seq: 7, created_at: 1800000000, kind: "send", client_id: CID, body_json: '{"origin_ts":1,"text":"hi"}' };
  const s = await relayCanonical(m);
  assert.equal(
    s,
    ["prosper-channel-relay-v1", m.email, MAC, MID, "7", "1800000000", "send", CID, await sha256Hex(m.body_json)].join("\n"),
  );
  assert.equal(s.split("\n").length, 9, "no expires_at line");
  assert.notEqual(await relayCanonical({ ...m, body_json: '{"text":"hi","origin_ts":1}' }), s, "the bytes, not the object");
});

test("logic: downDecision is rules 2 and 3; macDecision refuses a foreign Bearer", () => {
  const g = { alert: 1, mac_token: 0, device: 1, enabled: 1 };
  assert.equal(downDecision(g), null);
  assert.deepEqual(downDecision({ ...g, alert: 0 }), { status: 403, error: "not_a_phone" });
  assert.deepEqual(downDecision({ ...g, mac_token: 1 }), { status: 403, error: "not_a_phone" });
  assert.deepEqual(downDecision({ ...g, device: 0 }), { status: 403, error: "forbidden" });
  assert.deepEqual(downDecision({ ...g, enabled: 0 }), { status: 409, error: "mac_not_enrolled" });
  assert.deepEqual(downDecision({ ...g, enabled: null }), { status: 409, error: "mac_not_enrolled" });
  assert.deepEqual(downDecision(null), { status: 403, error: "not_a_phone" });
  const m = { device: 1, enabled: 1, token_ok: 1 };
  assert.equal(macDecision(m), null);
  assert.deepEqual(macDecision({ ...m, device: 0 }), { status: 403, error: "forbidden" });
  assert.deepEqual(macDecision({ ...m, token_ok: 0 }), { status: 403, error: "forbidden" });
  assert.deepEqual(macDecision({ ...m, token_ok: 0, enabled: 0 }), { status: 403, error: "forbidden" }, "a foreign Bearer learns nothing");
  assert.deepEqual(macDecision({ ...m, enabled: 0 }), { status: 409, error: "mac_not_enrolled" });
  assert.deepEqual(macDecision({ ...m, enabled: null, token_ok: 0 }), { status: 409, error: "mac_not_enrolled" });
});

test("logic: the alert is generic per kind, never content; a delivered receipt is silent; sessions has none", () => {
  assert.deepEqual(alertText("reply", { text: "secret" }), { body: "New reply", sound: true });
  assert.deepEqual(alertText("prompt", {}), { body: "A session is asking something", sound: true });
  assert.deepEqual(alertText("receipt", { status: "delivered" }), { body: "Message delivered", sound: false });
  assert.deepEqual(alertText("receipt", { status: "no_such_session" }), { body: "Message not delivered", sound: true });
  assert.equal(alertText("sessions", {}), null);
  const p = channelAlertPayload(MAC, "Studio", MID, alertText("reply", {}));
  assert.deepEqual(p, { aps: { alert: { title: "Studio", body: "New reply" }, "thread-id": MAC, sound: "default" }, mac_id: MAC, kind: "channel", id: MID });
  assert.equal(channelAlertPayload(MAC, "Studio", MID, alertText("receipt", { status: "delivered" })).aps.sound, undefined);
});

test("logic: textOk and the envelope shape", () => {
  assert.ok(textOk("a\tb\nc"));
  assert.ok(!textOk("a\rb"));
  assert.ok(!textOk("\uD800"));
  const row = { email: "e", mac_id: MAC, dir: "up", seq: 1, id: MID, kind: "reply", client_id: CID, body_json: "{}", relay_sig: null, state: null, created_at: 5, purge_at: 9 };
  assert.deepEqual(Object.keys(envelope(row)), ["v", "id", "seq", "dir", "kind", "mac_id", "email", "client_id", "created_at", "body_json"]);
  assert.equal(envelope({ ...row, dir: "down", state: "pending", relay_sig: "sig" }).state, "pending");
  assert.equal(envelope(row).email, "e");
  assert.equal(envelope({ ...row, dir: "down", state: "pending", relay_sig: "sig" }).email, "e");
  assert.ok(!("purge_at" in envelope(row)));
});
