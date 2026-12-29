import { test } from "node:test";
import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { stripTypeScriptTypes } from "node:module";
import { DatabaseSync } from "node:sqlite";
import { sendApns } from "../src/pushLogic.mjs";
import { acctTag } from "../src/wakeId.mjs";
import { relayCanonical, SEND_LIMIT, POST_LIMIT, PURGE_S, SIGNIN_LIMIT, SIGNIN_WINDOW_S } from "../src/channelLogic.mjs";
import { sendMessage, postMessage, pull, feed, listMacs, enroll, channelPurgeStatements } from "../src/channelStore.mjs";
import { putToken, runCron, purgeAccount, purgeMac, logout, macTokenStatement } from "../src/pushStore.mjs";

// The real requireSession and signDetached (#1089's loader, as middleware.test.mjs): node strips the
// types but cannot resolve the extensionless "./util", so that import is pointed at util.ts.
const loadTs = async (name) => {
  const src = readFileSync(new URL(`../src/${name}.ts`, import.meta.url), "utf8");
  const utilUrl = new URL("../src/util.ts", import.meta.url).href;
  const js = stripTypeScriptTypes(src, { mode: "strip" }).replace('"./util"', JSON.stringify(utilUrl));
  assert.ok(js.includes(utilUrl), `${name}: the util import was rewritten`);
  return import(`data:text/javascript;base64,${Buffer.from(js).toString("base64")}`);
};
const { requireSession } = await loadTs("middleware");
const { signDetached } = await loadTs("jwt");

// One Ed25519 key for the file, as SUPPORTER_SIGNING_JWK; the public half verifies as the Mac would.
const pair = await crypto.subtle.generateKey({ name: "Ed25519" }, true, ["sign", "verify"]);
const JWK = JSON.stringify(await crypto.subtle.exportKey("jwk", pair.privateKey));
const b64url = (s) => Buffer.from(s.replace(/-/g, "+").replace(/_/g, "/"), "base64");

const PLANS = []; // [sql, args] of every SELECT run, for the plan audit at the end

// A D1 stand-in over node:sqlite (as pushStore.test.mjs), recording every statement run.
function d1(db, log, hook) {
  const exec = (sql, args, mode) => {
    hook?.(sql);
    log.push(sql.trim().split(/\s+/).slice(0, 3).join(" "));
    if (/^\s*SELECT/i.test(sql)) PLANS.push([sql, args]);
    if (mode === "first") {
      const r = db.prepare(sql).get(...args);
      return r ? { ...r } : null;
    }
    if (mode === "all" || /^\s*SELECT/i.test(sql)) return { results: db.prepare(sql).all(...args).map((r) => ({ ...r })), meta: { changes: 0 } };
    return { results: [], meta: { changes: Number(db.prepare(sql).run(...args).changes) } };
  };
  const make = (sql, args = []) => ({
    bind: (...a) => make(sql, a),
    first: async () => exec(sql, args, "first"),
    all: async () => exec(sql, args, "all"),
    run: async () => exec(sql, args, "run"),
    runSync: () => exec(sql, args, "batch"),
  });
  return {
    prepare: (sql) => make(sql),
    batch: async (stmts) => {
      db.exec("BEGIN");
      try {
        const out = stmts.map((s) => s.runSync());
        db.exec("COMMIT");
        return out;
      } catch (e) {
        db.exec("ROLLBACK");
        throw e;
      }
    },
  };
}

function kvFake() {
  const m = new Map();
  return {
    m,
    get: async (k) => (m.has(k) ? m.get(k).v : null),
    put: async (k, v, o) => void m.set(k, { v, ttl: o?.expirationTtl }),
    delete: async (k) => void m.delete(k),
  };
}

const ALICE = "alice@example.com";
const BOB = "bob@example.com";
const MAC = "a".repeat(64);
const MAC2 = "c".repeat(64);
const BOB_MAC = "b".repeat(64);
const PHONE = "3F2504E0-4F89-11D3-9A0C-0305E82C3301";
const T0 = 1_800_000_000;
const sha = (s) => createHash("sha256").update(s).digest("hex");
// Bearers (fake): the phone, the Mac, a second Mac, a fresh session that never registered push, Bob's phone.
const TOKENS = { phone: "tok-phone", mac: "tok-mac", mac2: "tok-mac2", fresh: "tok-fresh", bob: "tok-bob-phone" };
const H = Object.fromEntries(Object.entries(TOKENS).map(([k, v]) => [k, sha(v)]));
let n = 0;
const uuid = () => `00000000-0000-4000-8000-${String(++n).padStart(12, "0")}`;

async function setup({ hook, send } = {}) {
  const raw = new DatabaseSync(":memory:");
  for (const f of readdirSync(new URL("../migrations/", import.meta.url)).sort()) {
    raw.exec(readFileSync(new URL(`../migrations/${f}`, import.meta.url), "utf8"));
  }
  const dev = raw.prepare(`INSERT INTO devices VALUES (?, ?, ?, 0, 0)`);
  dev.run(ALICE, MAC, "Studio");
  dev.run(ALICE, MAC2, "Laptop");
  dev.run(BOB, BOB_MAC, "Bob's Mac");
  const ses = raw.prepare(`INSERT INTO sessions VALUES (?, ?, 0, 0, NULL)`);
  for (const k of ["phone", "mac", "mac2", "fresh"]) ses.run(H[k], ALICE);
  ses.run(H.bob, BOB);
  const clock = { now: T0 };
  const log = [];
  const calls = [];
  const fetchFn = async (url, init) => {
    calls.push({ url, body: JSON.parse(init.body), headers: init.headers });
    return new Response(null, { status: 200 });
  };
  const pending = [];
  const kv = kvFake();
  const deps = {
    db: d1(raw, log, (sql) => hook?.(sql, raw)),
    send: send ?? ((p) => sendApns(fetchFn, { jwt: "test-jwt", topic: "eu.illegible.prosperios", timeoutMs: 50 }, p)),
    now: () => clock.now,
    defer: (p) => pending.push(p),
    kv,
    sign: (m) => signDetached(JWK, m),
  };
  const settle = async () => {
    while (pending.length) await pending.shift();
  };
  const rows = (sql, ...a) => raw.prepare(sql).all(...a).map((r) => ({ ...r }));
  // The phone registers its alert token through the real route; the Macs enroll.
  assert.equal((await putToken(deps, ALICE, { device_id: PHONE, kind: "alert", token: "1".repeat(64), env: "production" }, H.phone)).status, 204);
  assert.equal((await putToken(deps, BOB, { device_id: PHONE, kind: "alert", token: "2".repeat(64), env: "production" }, H.bob)).status, 204);
  const wakeId = `${await acctTag(ALICE)}-studio.local`;
  assert.equal((await enroll(deps, ALICE, H.mac, { mac_id: MAC, enabled: true, wake_id: wakeId })).status, 200);
  assert.equal((await enroll(deps, ALICE, H.mac2, { mac_id: MAC2, enabled: true })).status, 200);
  assert.equal((await enroll(deps, BOB, sha("tok-bob-mac"), { mac_id: BOB_MAC, enabled: true })).status, 200);
  log.length = 0;
  return { raw, deps, clock, log, calls, kv, settle, rows, wakeId };
}

const downReq = (text = "please reply with pong", extra = {}) => ({
  mac_id: MAC,
  client_id: uuid(),
  body_json: JSON.stringify({ origin_ts: T0, text }),
  ...extra,
});
const upReq = (kind, body, extra = {}) => ({ mac_id: MAC, kind, client_id: uuid(), body_json: JSON.stringify({ origin_ts: T0, ...body }), ...extra });
const say = (t, req = downReq(), who = "phone", email = ALICE) => sendMessage(t.deps, email, H[who], req);
const pullAs = (t, after, who = "mac", mac = MAC) => pull(t.deps, ALICE, H[who], { mac_id: mac, after });
const receipt = (id, status = "delivered") => upReq("receipt", { for: id, status, via: "say" });

// ---- the down path -------------------------------------------------------------

test("row 1: a send to an offline Mac stays pending until pulled (no expiry), arms the owned wake flag", async () => {
  const t = await setup();
  const r = await say(t);
  assert.equal(r.status, 201);
  const m = r.body.message;
  assert.equal(m.state, "pending");
  assert.equal(m.seq, 1);
  assert.match(m.id, /^m_[0-9a-f]{32}$/);
  assert.ok(!("expires_at" in m), "ruling OQ-2772: no expires_at");
  assert.ok(t.kv.m.get(`wake:${t.wakeId}`)?.v, "the wake flag is armed");
  assert.equal(t.kv.m.get(`wake:${t.wakeId}`).ttl, 604800);
  assert.equal(t.kv.m.get(`rl:wake:${t.wakeId}`).v, "1", "under POST /wake/:id's rate-limit key");
  t.clock.now += 2 * 86400; // two days offline: still pending, never expired
  const f = await feed(t.deps, ALICE, { mac_id: MAC });
  assert.equal(f.body.last_pull, null, "the phone shows waiting for the Mac");
  assert.deepEqual(f.body.messages.map((x) => [x.id, x.state]), [[m.id, "pending"]]);
  const p = await pullAs(t, 0);
  assert.deepEqual(p.body.messages.map((x) => x.id), [m.id]);
  assert.equal(p.body.head, 1);
  await pullAs(t, 1); // the ack
  const f2 = await feed(t.deps, ALICE, { mac_id: MAC });
  assert.equal(f2.body.messages[0].state, "pulled");
  assert.equal(f2.body.last_pull, t.clock.now);
  assert.equal((await pullAs(t, 1)).body.messages.length, 0);
});

test("row 1: the wake flag is armed only for a wake_id this account owns", async () => {
  const t = await setup();
  const foreign = `${await acctTag(BOB)}-bobs-mac`;
  assert.equal((await enroll(t.deps, ALICE, H.mac, { mac_id: MAC, enabled: true, wake_id: foreign })).status, 200);
  assert.equal((await say(t)).status, 201);
  assert.equal(t.kv.m.has(`wake:${foreign}`), false, "Bob's Mac is never woken by Alice");
  assert.equal(t.kv.m.has(`rl:wake:${foreign}`), false);
  assert.equal((await say(t, downReq("x", { mac_id: MAC2 }))).status, 201, "no wake_id: stored, nothing armed");
});

test("row 4: the same client_id is one row (send and post), and the repeat answers 200 with the stored row", async () => {
  const t = await setup();
  const req = downReq();
  const a = await say(t, req);
  const b = await say(t, { ...req, body_json: JSON.stringify({ origin_ts: T0, text: "changed" }) });
  assert.equal(a.status, 201);
  assert.equal(b.status, 200);
  assert.equal(b.body.message.id, a.body.message.id);
  assert.equal(b.body.message.body_json, req.body_json, "byte for byte, the first body");
  assert.equal(t.rows(`SELECT * FROM channel_messages`).length, 1);
  const up = receipt(a.body.message.id);
  assert.equal((await postMessage(t.deps, ALICE, H.mac, up)).status, 201);
  assert.equal((await postMessage(t.deps, ALICE, H.mac, up)).status, 200);
  assert.equal(t.rows(`SELECT * FROM channel_messages WHERE dir = 'up'`).length, 1);
  await t.settle();
  assert.equal(t.calls.length, 1, "one alert for one receipt");
});

test("another account's mac gives 403, and the email always comes from the session", async () => {
  const t = await setup();
  assert.deepEqual(await say(t, downReq("x", { mac_id: BOB_MAC })), { status: 403, body: { error: "forbidden" } });
  assert.deepEqual(await say(t, downReq("x", { mac_id: "d".repeat(64) })), { status: 403, body: { error: "forbidden" } });
  assert.equal((await say(t, downReq("x", { email: BOB, mac_id: BOB_MAC }))).status, 403, "a body email is ignored");
  assert.equal((await feed(t.deps, ALICE, { mac_id: BOB_MAC })).status, 403);
  assert.equal((await pull(t.deps, ALICE, sha("tok-bob-mac"), { mac_id: BOB_MAC, after: 0 })).status, 403);
  assert.equal((await enroll(t.deps, ALICE, H.mac, { mac_id: BOB_MAC, enabled: true })).status, 403);
  assert.equal(t.rows(`SELECT * FROM channel_messages`).length, 0);
});

test("the Mac's token cannot send (not_a_phone), even after it registers an alert token", async () => {
  const t = await setup();
  assert.deepEqual(await say(t, downReq(), "mac"), { status: 403, body: { error: "not_a_phone" } });
  await putToken(t.deps, ALICE, { device_id: PHONE.replace("3F", "4F"), kind: "alert", token: "3".repeat(64), env: "production" }, H.mac);
  assert.deepEqual(await say(t, downReq(), "mac"), { status: 403, body: { error: "not_a_phone" } });
  assert.deepEqual(await say(t, downReq("x", { mac_id: MAC2 }), "mac"), { status: 403, body: { error: "not_a_phone" } }, "nor to another Mac");
  assert.equal(t.rows(`SELECT * FROM channel_messages`).length, 0);
});

test("a Bearer with no alert token cannot send", async () => {
  const t = await setup();
  assert.deepEqual(await say(t, downReq(), "fresh"), { status: 403, body: { error: "not_a_phone" } });
  assert.deepEqual(await say(t, downReq(), "bob"), { status: 403, body: { error: "not_a_phone" } }, "Bob's alert row is Bob's account");
});

test("row 10: a send to a disabled or signed-out Mac is 409 mac_not_enrolled", async () => {
  const t = await setup();
  assert.equal((await enroll(t.deps, ALICE, H.mac, { mac_id: MAC, enabled: false })).status, 200);
  assert.deepEqual(await say(t), { status: 409, body: { error: "mac_not_enrolled" } });
  assert.equal((await enroll(t.deps, ALICE, H.mac, { mac_id: MAC, enabled: true })).status, 200);
  assert.equal((await say(t)).status, 201);
  // The Mac signs out without its disable landing: logout takes its enrolment.
  await logout(t.deps, H.mac);
  assert.deepEqual(await say(t), { status: 409, body: { error: "mac_not_enrolled" } });
  assert.equal(t.rows(`SELECT * FROM channel_macs WHERE mac_id = ?`, MAC).length, 0);
  assert.equal(t.rows(`SELECT * FROM channel_macs WHERE mac_id = ?`, MAC2).length, 1, "the other Mac stays");
});

test("row 9: a signed-out phone cannot send: its session and its alert token are gone", async () => {
  const t = await setup();
  assert.equal((await say(t)).status, 201);
  await logout(t.deps, H.phone);
  assert.equal(t.rows(`SELECT * FROM push_tokens WHERE token_hash = ?`, H.phone).length, 0);
  assert.equal(await gate(t, TOKENS.phone), 401, "requireSession refuses the revoked Bearer");
  assert.deepEqual(await say(t), { status: 403, body: { error: "not_a_phone" } }, "and the alert row is gone too");
  assert.equal(t.rows(`SELECT * FROM channel_macs`).length, 3, "a phone's logout takes no Mac's enrolment");
});

test("relay_sig verifies with the public key over the relay string", async () => {
  const t = await setup();
  await say(t);
  const m = (await pullAs(t, 0)).body.messages[0];
  const canonical = await relayCanonical({ ...m, email: ALICE });
  const good = await crypto.subtle.verify("Ed25519", pair.publicKey, b64url(m.relay_sig), new TextEncoder().encode(canonical));
  assert.ok(good, "the Mac's embedded key verifies it");
  const other = await relayCanonical({ ...m, email: BOB });
  assert.ok(!(await crypto.subtle.verify("Ed25519", pair.publicKey, b64url(m.relay_sig), new TextEncoder().encode(other))));
  const reseq = await relayCanonical({ ...m, email: ALICE, seq: m.seq + 1 });
  assert.ok(!(await crypto.subtle.verify("Ed25519", pair.publicKey, b64url(m.relay_sig), new TextEncoder().encode(reseq))));
});

test("rate limits: 30 sends per 15 min per mac, 120 posts per minute per mac", async () => {
  const t = await setup();
  for (let i = 0; i < SEND_LIMIT; i++) assert.equal((await say(t)).status, 201);
  assert.deepEqual(await say(t), { status: 429, body: { error: "rate_limited" } });
  assert.equal((await say(t, downReq("x", { mac_id: MAC2 }))).status, 201, "per mac");
  const key = `rl:chsend:${await acctTag(ALICE)}:${MAC}`;
  assert.equal(t.kv.m.get(key).ttl, 900);
  t.kv.m.delete(key); // the KV TTL lapses
  assert.equal((await say(t)).status, 201);
  const id = t.rows(`SELECT id FROM channel_messages WHERE dir = 'down' LIMIT 1`)[0].id;
  for (let i = 0; i < POST_LIMIT; i++) assert.equal((await postMessage(t.deps, ALICE, H.mac, receipt(id))).status, 201);
  assert.deepEqual(await postMessage(t.deps, ALICE, H.mac, receipt(id)), { status: 429, body: { error: "rate_limited" } });
  assert.equal(t.kv.m.get(`rl:chpost:${await acctTag(ALICE)}:${MAC}`).ttl, 60);
});

// ---- the up path --------------------------------------------------------------

test("row 3: the feed after a seq returns receipts; the alert carries only a kind and an id", async () => {
  const t = await setup();
  const s = (await say(t)).body.message;
  await pullAs(t, 0);
  const rc = await postMessage(t.deps, ALICE, H.mac, receipt(s.id));
  assert.equal(rc.status, 201);
  const reply = upReq("reply", { to: s.id, session: { name: "api", title: "API" }, text: "pong", unprompted: false });
  const rp = await postMessage(t.deps, ALICE, H.mac, reply);
  await t.settle();
  // The phone was offline: the rows wait; the feed after the up seq it has returns the rest.
  const all = await feed(t.deps, ALICE, { mac_id: MAC });
  assert.deepEqual(all.body.messages.map((m) => [m.dir, m.kind]), [["down", "send"], ["up", "receipt"], ["up", "reply"]]);
  const after = await feed(t.deps, ALICE, { mac_id: MAC, after_up: String(rc.body.message.seq), after_down: "1" });
  assert.deepEqual(after.body.messages.map((m) => m.id), [rp.body.message.id]);
  assert.equal(t.calls.length, 2);
  const [delivered, replied] = t.calls;
  assert.deepEqual(replied.body, { aps: { alert: { title: "Studio", body: "New reply" }, "thread-id": MAC, sound: "default" }, mac_id: MAC, kind: "channel", id: rp.body.message.id });
  assert.ok(!JSON.stringify(replied.body).includes("pong"), "never content");
  assert.equal(delivered.body.aps.sound, undefined, "a delivered receipt is silent");
  assert.equal(delivered.body.aps.alert.body, "Message delivered");
});

test("a post naming an unknown down id is 400 unknown_for; sessions posts push nothing and keep the newest", async () => {
  const t = await setup();
  assert.deepEqual(await postMessage(t.deps, ALICE, H.mac, receipt("m_" + "f".repeat(32))), { status: 400, body: { error: "unknown_for" } });
  const s = (await say(t, downReq("x", { mac_id: MAC2 }))).body.message;
  assert.equal((await postMessage(t.deps, ALICE, H.mac, receipt(s.id))).status, 400, "another Mac's down id");
  const list = (name) => upReq("sessions", { sessions: [{ name, title: name, state: "idle" }] });
  assert.equal((await postMessage(t.deps, ALICE, H.mac, list("api"))).status, 201);
  assert.equal((await postMessage(t.deps, ALICE, H.mac, list("api-qa"))).status, 201);
  await t.settle();
  assert.equal(t.calls.length, 0);
  const kept = t.rows(`SELECT body_json FROM channel_messages WHERE kind = 'sessions'`);
  assert.equal(kept.length, 1);
  assert.match(kept[0].body_json, /api-qa/);
});

test("GET /channel/macs lists the account's enrolled Macs with names, enabled and last_pull", async () => {
  const t = await setup();
  await enroll(t.deps, ALICE, H.mac2, { mac_id: MAC2, enabled: false });
  await pullAs(t, 0);
  const r = await listMacs(t.deps, ALICE);
  assert.deepEqual(r.body, {
    server_now: T0,
    macs: [
      { mac_id: MAC2, name: "Laptop", enabled: false, last_pull: null },
      { mac_id: MAC, name: "Studio", enabled: true, last_pull: T0 },
    ],
  });
  assert.deepEqual((await listMacs(t.deps, BOB)).body.macs.map((m) => m.mac_id), [BOB_MAC]);
});

// ---- deletion and purge ----------------------------------------------------------

test("account deletion purges channel_messages and channel_macs of that account only", async () => {
  const t = await setup();
  await say(t);
  await postMessage(t.deps, ALICE, H.mac, upReq("sessions", { sessions: [] }));
  await purgeAccount(t.deps, ALICE);
  assert.equal(t.rows(`SELECT * FROM channel_messages WHERE email = ?`, ALICE).length, 0);
  assert.equal(t.rows(`SELECT * FROM channel_macs WHERE email = ?`, ALICE).length, 0);
  assert.equal(t.rows(`SELECT * FROM channel_macs WHERE email = ?`, BOB).length, 1);
});

test("lifecycle dropped owner: a deleted Mac's rows purge, the other Mac's stay", async () => {
  const t = await setup();
  await say(t);
  await say(t, downReq("x", { mac_id: MAC2 }));
  await purgeMac(t.deps, ALICE, MAC);
  assert.equal(t.rows(`SELECT * FROM channel_messages WHERE mac_id = ?`, MAC).length, 0);
  assert.equal(t.rows(`SELECT * FROM channel_macs WHERE mac_id = ?`, MAC).length, 0);
  assert.equal(t.rows(`SELECT * FROM channel_messages WHERE mac_id = ?`, MAC2).length, 1);
  assert.deepEqual(await pullAs(t, 0), { status: 409, body: { error: "mac_not_enrolled" } });
});

test("the purge never serves an overdue row, and a seq is not reused after the purge", async () => {
  const t = await setup();
  await say(t);
  await say(t);
  await postMessage(t.deps, ALICE, H.mac, upReq("sessions", { sessions: [] }));
  t.clock.now += PURGE_S; // purge_at reached; the daily cron has not run yet
  assert.equal((await pullAs(t, 0)).body.messages.length, 0);
  assert.equal((await feed(t.deps, ALICE, { mac_id: MAC })).body.messages.length, 0);
  await t.deps.db.batch(channelPurgeStatements(t.deps.db, t.clock.now));
  assert.equal(t.rows(`SELECT * FROM channel_messages WHERE mac_id = ?`, MAC).length, 0);
  assert.deepEqual(t.rows(`SELECT down_seq, up_seq FROM channel_macs WHERE mac_id = ?`, MAC), [{ down_seq: 2, up_seq: 1 }]);
  const next = await say(t);
  assert.equal(next.body.message.seq, 3, "above the purged rows");
  assert.equal((await pullAs(t, 0)).body.messages[0].seq, 3);
});

test("section 14: the purge runs only from the daily cron, never the minute cron", async () => {
  const t = await setup();
  await say(t);
  t.clock.now += PURGE_S;
  await runCron(t.deps); // what the "* * * * *" branch runs (push.ts pushCron)
  assert.equal(t.rows(`SELECT * FROM channel_messages`).length, 1, "the minute cron leaves it");
  const src = readFileSync(new URL("../src/index.ts", import.meta.url), "utf8");
  const body = src.slice(src.indexOf("async scheduled("));
  const minute = body.indexOf(`if (event.cron === "* * * * *") return pushCron(env, ctx);`);
  const purge = body.indexOf("channelPurgeStatements(env.DB, nowSec())");
  assert.ok(minute >= 0 && purge > minute, "the minute branch returns before the purge");
  assert.equal(body.split("channelPurgeStatements").length, 2, "one call site, in the daily branch");
});

// ---- section 14: request and row budget -------------------------------------------------

test("section 14: a pull with nothing new makes no write; a pull that moves the cursor makes one UPDATE", async () => {
  const t = await setup();
  await say(t);
  await pullAs(t, 0); // first pull: last_pull is written
  t.log.length = 0;
  t.clock.now += 30;
  assert.equal((await pullAs(t, 0)).body.messages.length, 1, "unacked: served again");
  assert.deepEqual(t.log.filter((s) => !s.startsWith("SELECT")), [], "nothing new: read-only");
  t.log.length = 0;
  assert.equal((await pullAs(t, 1)).body.messages.length, 0);
  assert.deepEqual(t.log.filter((s) => !s.startsWith("SELECT")), ["UPDATE channel_macs SET"], "the ack is one UPDATE");
  assert.equal(t.rows(`SELECT pull_cursor FROM channel_macs WHERE mac_id = ?`, MAC)[0].pull_cursor, 1);
  t.log.length = 0;
  await pullAs(t, 1);
  assert.deepEqual(t.log.filter((s) => !s.startsWith("SELECT")), [], "the same cursor within the minute: no write");
  t.clock.now += 60;
  t.log.length = 0;
  await pullAs(t, 1);
  assert.deepEqual(t.log.filter((s) => !s.startsWith("SELECT")), ["UPDATE channel_macs SET"], "last_pull at most once a minute");
  assert.equal(t.rows(`SELECT last_pull FROM channel_macs WHERE mac_id = ?`, MAC)[0].last_pull, t.clock.now);
});

test("section 14: a pull's after is clamped to the head, so a bogus cursor cannot swallow later sends", async () => {
  const t = await setup();
  await say(t);
  const p = await pullAs(t, 1000);
  assert.equal(p.body.head, 1);
  assert.equal(t.rows(`SELECT pull_cursor FROM channel_macs WHERE mac_id = ?`, MAC)[0].pull_cursor, 1);
  await say(t);
  assert.deepEqual((await pullAs(t, 1)).body.messages.map((m) => m.seq), [2], "the next send is served");
  assert.equal((await pullAs(t, 0)).body.messages.length, 1, "unacked: served again");
  await pullAs(t, 2); // the ack
  assert.equal((await pullAs(t, 0)).body.messages.length, 0, "a regressed cursor gets nothing twice");
});

// ---- lifecycle ---------------------------------------------------------------------

test("lifecycle stop during start: a disable that lands while a pull is in flight serves nothing new", async () => {
  // Armed with a statement pattern: right before that statement of the pull runs (after its gate
  // read), the Mac's disable lands.
  let armed = null;
  const SERVE = /FROM channel_messages m WHERE m.email = \?1 AND m.mac_id = \?2 AND m.dir = 'down' AND m.seq > \?4/;
  const ACK = /^\s*UPDATE channel_macs SET pull_cursor/;
  const t = await setup({
    hook: (sql, raw) => {
      if (armed?.test(sql)) {
        armed = null;
        raw.prepare(`UPDATE channel_macs SET enabled = 0 WHERE mac_id = ?`).run(MAC);
      }
    },
  });
  await say(t);
  armed = SERVE;
  const r = await pullAs(t, 0);
  assert.equal(armed, null, "the hook ran");
  assert.equal(r.status, 200);
  assert.deepEqual(r.body.messages, []);
  await enroll(t.deps, ALICE, H.mac, { mac_id: MAC, enabled: true });
  armed = ACK;
  t.clock.now += 120;
  const acked = await pullAs(t, 1); // the cursor-moving path (the batch)
  assert.equal(armed, null, "the hook ran");
  assert.deepEqual(acked.body.messages, []);
  assert.equal(t.rows(`SELECT pull_cursor FROM channel_macs WHERE mac_id = ?`, MAC)[0].pull_cursor, 0, "a disabled Mac's ack is not stored");
});

// requireSession, then the store, as channel.ts wires it: -> the status.
async function gate(t, token) {
  let status = 200;
  const c = {
    req: { header: (k) => (k === "Authorization" ? `Bearer ${token}` : undefined) },
    env: { DB: t.deps.db },
    executionCtx: { waitUntil: () => {} },
    set: () => {},
    json: (_b, s) => ((status = s), s),
  };
  await requireSession(c, async () => {});
  return status;
}

test("lifecycle early exit: a revoked Bearer is 401 before any channel read; a phone's Bearer pulling is 403", async () => {
  const t = await setup();
  await say(t);
  assert.equal(await gate(t, TOKENS.mac), 200);
  assert.equal(await gate(t, "not-a-session"), 401);
  t.raw.prepare(`DELETE FROM sessions WHERE token_hash = ?`).run(H.mac);
  t.log.length = 0;
  assert.equal(await gate(t, TOKENS.mac), 401);
  assert.ok(!t.log.some((s) => /channel/.test(s)), "the 401 stops before the store");
  assert.deepEqual(await pullAs(t, 0, "phone"), { status: 403, body: { error: "forbidden" } });
  assert.deepEqual(await postMessage(t.deps, ALICE, H.phone, upReq("sessions", { sessions: [] })), { status: 403, body: { error: "forbidden" } });
  assert.deepEqual(await pullAs(t, 0, "mac", "e".repeat(64)), { status: 403, body: { error: "forbidden" } }, "not a devices row");
});

test("lifecycle foreign signer: an up post or pull with another Mac's Bearer is 403", async () => {
  const t = await setup();
  const s = (await say(t)).body.message;
  assert.deepEqual(await postMessage(t.deps, ALICE, H.mac2, receipt(s.id)), { status: 403, body: { error: "forbidden" } });
  assert.deepEqual(await pullAs(t, 0, "mac2"), { status: 403, body: { error: "forbidden" } });
  assert.equal(t.rows(`SELECT * FROM channel_messages WHERE dir = 'up'`).length, 0);
  assert.equal((await postMessage(t.deps, ALICE, H.mac, receipt(s.id))).status, 201, "the Mac's own Bearer");
});

test("lifecycle failed rollback: a failing push send leaves the posted row stored and the request 2xx", async () => {
  const t = await setup({
    send: async () => {
      throw new Error("apns down");
    },
  });
  const s = (await say(t)).body.message;
  const r = await postMessage(t.deps, ALICE, H.mac, receipt(s.id, "not_delivered"));
  assert.equal(r.status, 201);
  await t.settle(); // the deferred alert throws inside and is caught
  assert.equal(t.rows(`SELECT * FROM channel_messages WHERE dir = 'up'`).length, 1);
  assert.equal((await feed(t.deps, ALICE, { mac_id: MAC, after_down: "1" })).body.messages[0].id, r.body.message.id);
});

test("lifecycle failed rollback: a failed signature rolls the send back (503); the retry with the same client_id stores it signed", async () => {
  const t = await setup();
  const sign = t.deps.sign;
  t.deps.sign = async () => {
    throw new Error("bad key");
  };
  const req = downReq();
  assert.deepEqual(await say(t, req), { status: 503, body: { error: "relay_unavailable" } });
  assert.equal(t.rows(`SELECT * FROM channel_messages`).length, 0, "rolled back");
  assert.equal(t.kv.m.has(`wake:${t.wakeId}`), false, "nothing armed for a failed send");
  t.deps.sign = sign;
  const r = await say(t, req);
  assert.equal(r.status, 201);
  assert.ok(r.body.message.relay_sig);
  // The rollback failing too: the row stays unsigned, no pull serves it, the retry signs it.
  t.deps.sign = async () => {
    throw new Error("bad key");
  };
  const db = t.deps.db;
  t.deps.db = { ...db, prepare: (sql) => (sql.startsWith("DELETE") ? { bind: () => ({ run: async () => { throw new Error("d1 down"); } }) } : db.prepare(sql)) };
  const req2 = downReq();
  assert.equal((await say(t, req2)).status, 503);
  t.deps.db = db;
  t.deps.sign = sign;
  assert.deepEqual((await pullAs(t, 0)).body.messages.map((m) => m.seq), [1], "the unsigned row is not served");
  assert.equal((await say(t, req2)).status, 200);
  assert.deepEqual((await pullAs(t, 1)).body.messages.map((m) => m.seq), [2]);
});

// ---- round 2: a Mac's sign-in never sends -------------------------------------------------

const activate = (t, who) => t.deps.db.batch([macTokenStatement(t.deps.db, H[who], ALICE, t.clock.now)]); // /activate's row
const alertAs = (t, who, c) =>
  putToken(t.deps, ALICE, { device_id: `9C2D4E11-0000-4000-8000-00000000000${c}`, kind: "alert", token: c.repeat(64), env: "production" }, H[who]);

test("round 2: an activated Mac's Bearer cannot send after its device row is deleted", async () => {
  const t = await setup();
  await activate(t, "mac");
  await purgeMac(t.deps, ALICE, MAC); // the device deletion takes channel_macs, not the token row
  assert.equal(t.rows(`SELECT * FROM channel_mac_tokens WHERE token_hash = ?`, H.mac).length, 1);
  await alertAs(t, "mac", "5");
  assert.deepEqual(await say(t, downReq("x", { mac_id: MAC2 }), "mac"), { status: 403, body: { error: "not_a_phone" } });
});

test("round 2: a Mac's Bearer that activated but never enrolled cannot send, even with an alert token", async () => {
  const t = await setup();
  assert.equal((await say(t, downReq(), "fresh")).body.error, "not_a_phone", "no alert token yet");
  await activate(t, "fresh");
  await alertAs(t, "fresh", "6");
  assert.deepEqual(await say(t, downReq(), "fresh"), { status: 403, body: { error: "not_a_phone" } });
  const src = readFileSync(new URL("../src/account.ts", import.meta.url), "utf8");
  const act = src.slice(src.indexOf("export async function activateDevice"), src.indexOf("export async function listDevices"));
  assert.match(act, /macTokenStatement\(c\.env\.DB, c\.get\("tokenHash"\), email, now\)/, "/activate records the Bearer");
});

test("round 2: a phone Bearer cannot enroll (403 not_a_mac)", async () => {
  const t = await setup();
  assert.deepEqual(await enroll(t.deps, ALICE, H.phone, { mac_id: MAC, enabled: true }), { status: 403, body: { error: "not_a_mac" } });
  assert.equal(t.rows(`SELECT mac_token_hash FROM channel_macs WHERE mac_id = ?`, MAC)[0].mac_token_hash, H.mac, "unchanged");
  assert.equal(t.rows(`SELECT * FROM channel_mac_tokens WHERE token_hash = ?`, H.phone).length, 0);
  assert.equal((await say(t)).status, 201, "the phone still sends");
});

test("round 2: a disable answers each pending send with a mac_signed_out receipt and an alert; nothing old is pulled", async () => {
  const t = await setup();
  const a = (await say(t)).body.message;
  const b = (await say(t)).body.message;
  await enroll(t.deps, ALICE, H.mac, { mac_id: MAC, enabled: false });
  await t.settle();
  const up = (await feed(t.deps, ALICE, { mac_id: MAC })).body.messages.filter((m) => m.dir === "up");
  assert.deepEqual(up.map((m) => JSON.parse(m.body_json)), [
    { origin_ts: T0, for: a.id, status: "not_delivered", reason: "mac_signed_out" },
    { origin_ts: T0, for: b.id, status: "not_delivered", reason: "mac_signed_out" },
  ]);
  assert.equal(t.calls.length, 1, "one alert for the batch");
  assert.equal(t.calls[0].body.aps.alert.body, "Message not delivered");
  await enroll(t.deps, ALICE, H.mac, { mac_id: MAC, enabled: false }); // a repeat makes no second receipt
  assert.equal(t.rows(`SELECT * FROM channel_messages WHERE dir = 'up'`).length, 2);
  await enroll(t.deps, ALICE, H.mac, { mac_id: MAC, enabled: true });
  assert.deepEqual((await pullAs(t, 0)).body.messages, [], "the old sends are not served");
  assert.equal((await say(t)).status, 201);
  assert.deepEqual((await pullAs(t, 0)).body.messages.map((m) => m.seq), [3]);
});

test("round 2: logout clears the token-set row and answers the Mac's pending sends", async () => {
  const t = await setup();
  const a = (await say(t)).body.message;
  assert.equal(t.rows(`SELECT * FROM channel_mac_tokens WHERE token_hash = ?`, H.mac).length, 1, "enroll recorded it");
  await logout(t.deps, H.mac);
  assert.equal(t.rows(`SELECT * FROM channel_mac_tokens WHERE token_hash = ?`, H.mac).length, 0);
  assert.equal(t.rows(`SELECT * FROM channel_mac_tokens WHERE token_hash = ?`, H.mac2).length, 1, "only that Bearer's");
  const rc = t.rows(`SELECT body_json FROM channel_messages WHERE dir = 'up' AND mac_id = ?`, MAC);
  assert.deepEqual(rc.map((r) => JSON.parse(r.body_json).for), [a.id]);
  assert.equal(t.calls.length, 1);
  await purgeAccount(t.deps, ALICE);
  assert.equal(t.rows(`SELECT * FROM channel_mac_tokens WHERE email = ?`, ALICE).length, 0, "account deletion purges by email");
});

// ---- kind signin (#2939) --------------------------------------------------------------------

const signinId = () => "si-" + String(++n).padStart(26, "a");
const askSignin = (t, id = signinId(), extra = {}, who = "mac") => postMessage(t.deps, ALICE, H[who], upReq("signin", { for: id }, extra));
const signinRows = (t) => t.rows(`SELECT * FROM channel_messages WHERE kind = 'signin'`);

test("signin: 201, and the push is the Mac's name, a fixed text with sound, the Mac's id and the request's id", async () => {
  const t = await setup();
  const id = signinId();
  assert.deepEqual(await askSignin(t, id), { status: 201, body: { server_now: T0, id } });
  await t.settle();
  assert.equal(t.calls.length, 1);
  // The whole object: a `session` key would make an old phone app open that session.
  assert.deepEqual(t.calls[0].body, {
    aps: { alert: { title: "Studio", body: "A sign-in is asked for" }, "thread-id": MAC, sound: "default" },
    mac_id: MAC,
    kind: "signin",
    id,
  });
  assert.equal(t.calls[0].headers["apns-push-type"], "alert");
  assert.equal(t.calls[0].headers["apns-priority"], "10");
  assert.equal(t.calls[0].headers["apns-expiration"], String(T0 + 1800), "over with the request");
});

test("signin: no other channel push has an expiry", async () => {
  const t = await setup();
  const s = (await say(t)).body.message;
  await postMessage(t.deps, ALICE, H.mac, receipt(s.id));
  await postMessage(t.deps, ALICE, H.mac, upReq("reply", { session: { name: "api" }, text: "x", unprompted: true }));
  await t.settle();
  assert.equal(t.calls.length, 2);
  for (const c of t.calls) assert.equal("apns-expiration" in c.headers, false);
});

test("signin: an extra key or a wrong id is 400, with nothing stored and nothing pushed", async () => {
  const t = await setup();
  const id = signinId();
  const refused = { status: 400, body: { error: "invalid_body" } };
  for (const body of [{ for: id, url: "https://sso.example.com" }, { for: id, session: { name: "api" } }, {}, { for: "si-1" }, { for: id + "a" }]) {
    assert.deepEqual(await postMessage(t.deps, ALICE, H.mac, upReq("signin", body)), refused);
  }
  assert.deepEqual(await askSignin(t, id, { target: "work" }), refused);
  await t.settle();
  assert.equal(signinRows(t).length + t.calls.length, 0);
});

test("signin: the Mac checks of the other kinds: not enrolled is 409, a foreign signer or Mac is 403", async () => {
  const t = await setup();
  const forbidden = { status: 403, body: { error: "forbidden" } };
  assert.deepEqual(await askSignin(t, signinId(), {}, "mac2"), forbidden, "another Mac's Bearer");
  assert.deepEqual(await askSignin(t, signinId(), {}, "phone"), forbidden, "a phone's Bearer");
  assert.deepEqual(await askSignin(t, signinId(), { mac_id: BOB_MAC }), forbidden, "another account's Mac");
  await enroll(t.deps, ALICE, H.mac, { mac_id: MAC, enabled: false });
  assert.deepEqual(await askSignin(t), { status: 409, body: { error: "mac_not_enrolled" } });
  await t.settle();
  assert.equal(signinRows(t).length + t.calls.length, 0);
});

test("signin: one push per id: repeated with the same or another client_id, at once, and a day later", async () => {
  const t = await setup();
  const id = signinId();
  const req = upReq("signin", { for: id });
  const all = await Promise.all([req, req, { ...req, client_id: uuid() }].map((r) => postMessage(t.deps, ALICE, H.mac, r)));
  assert.deepEqual(all.map((r) => r.status).sort(), [200, 200, 201]);
  t.clock.now += 86400;
  assert.deepEqual(await postMessage(t.deps, ALICE, H.mac, req), { status: 200, body: { server_now: t.clock.now, id } });
  assert.equal((await askSignin(t, id)).status, 200, "another client_id");
  await t.settle();
  assert.equal(t.calls.length, 1);
  assert.equal(signinRows(t).length, 1);
  assert.equal((await askSignin(t, id, { mac_id: MAC2 }, "mac2")).status, 201, "an id is its Mac's own");
  assert.equal((await postMessage(t.deps, ALICE, H.mac, { ...req, body_json: JSON.stringify({ origin_ts: T0, for: signinId() }) })).status, 201, "the id decides, not the client_id");
});

test("signin: past the limit of an hour the Mac gets 409 signin_limit and no push; the budget of other posts is untouched", async () => {
  const t = await setup();
  const first = signinId();
  assert.equal((await askSignin(t, first)).status, 201);
  t.clock.now += 60;
  for (let i = 1; i < SIGNIN_LIMIT; i++) assert.equal((await askSignin(t)).status, 201);
  const late = signinId();
  const limited = { status: 409, body: { error: "signin_limit" } };
  assert.deepEqual(await askSignin(t, late), limited);
  assert.equal((await askSignin(t, first)).status, 200, "a repeat is still told it was asked");
  assert.equal((await askSignin(t, signinId(), { mac_id: MAC2 }, "mac2")).status, 201, "per mac");
  await t.settle();
  assert.equal(t.calls.length, SIGNIN_LIMIT + 1);
  assert.equal([...t.kv.m.keys()].some((k) => k.startsWith("rl:chpost:")), false, "no post counter was touched");
  assert.equal((await postMessage(t.deps, ALICE, H.mac, upReq("sessions", { sessions: [] }))).status, 201, "other kinds go on");
  t.clock.now = T0 + SIGNIN_WINDOW_S - 1;
  assert.deepEqual(await askSignin(t, late), limited);
  t.clock.now++; // the first is an hour old: one place, and the refused id was never spent
  assert.equal((await askSignin(t, late)).status, 201);
  assert.deepEqual(await askSignin(t), limited);
});

test("signin: a full posts counter does not hold a sign-in back", async () => {
  const t = await setup();
  t.kv.m.set(`rl:chpost:${await acctTag(ALICE)}:${MAC}`, { v: String(POST_LIMIT) });
  assert.equal((await postMessage(t.deps, ALICE, H.mac, upReq("sessions", { sessions: [] }))).status, 429);
  assert.equal((await askSignin(t)).status, 201);
});

test("signin: a phone with no token gets no push, and the post is still 201", async () => {
  const t = await setup();
  t.raw.exec(`DELETE FROM push_tokens`);
  assert.equal((await askSignin(t)).status, 201);
  await t.settle();
  assert.equal(t.calls.length, 0);
});

test("signin: in no feed and no pull; seqs and cursors of the other kinds run on as if it were not there", async () => {
  const t = await setup();
  const s = (await say(t)).body.message;
  const a = await postMessage(t.deps, ALICE, H.mac, receipt(s.id));
  await askSignin(t);
  await askSignin(t);
  const b = await postMessage(t.deps, ALICE, H.mac, upReq("sessions", { sessions: [] }));
  assert.deepEqual([a.body.message.seq, b.body.message.seq], [1, 2]);
  const f = await feed(t.deps, ALICE, { mac_id: MAC });
  assert.deepEqual(f.body.messages.map((m) => [m.dir, m.kind, m.seq]), [["down", "send", 1], ["up", "receipt", 1], ["up", "sessions", 2]]);
  const p = await pullAs(t, 0);
  assert.deepEqual([p.body.head, p.body.messages.map((m) => m.kind)], [1, ["send"]]);
});

test("signin: the row keeps the id only, goes with the 7-day purge, and leaves the seq floors alone", async () => {
  const t = await setup();
  const id = signinId();
  await askSignin(t, id);
  const [row] = signinRows(t);
  assert.deepEqual([row.dir, row.client_id, row.body_json, row.purge_at], ["signin", id, "{}", T0 + PURGE_S]);
  await t.deps.db.batch(channelPurgeStatements(t.deps.db, T0 + PURGE_S));
  assert.equal(signinRows(t).length, 0);
  assert.deepEqual(t.rows(`SELECT down_seq, up_seq FROM channel_macs WHERE mac_id = ?`, MAC), [{ down_seq: 0, up_seq: 0 }]);
});

test("signin: a push that fails is logged by kind and result only, and the post stays 201", async (c) => {
  const lines = [];
  for (const m of ["log", "info", "warn", "error"]) c.mock.method(console, m, (...a) => lines.push(a.join(" ")));
  const t = await setup({
    send: async (p) => {
      throw new Error(`apns down for ${JSON.stringify(p.payload)}`);
    },
  });
  assert.equal((await askSignin(t)).status, 201);
  await t.settle();
  assert.deepEqual(lines, ["channel: signin alert failed"]);
});

// ---- the plan audit (section 14: no scans) -------------------------------------------------

test("round 2: every envelope carries the account email, both directions (send, pull, post, feed)", async () => {
  const t = await setup();
  const s = await say(t);
  assert.equal(s.body.message.email, ALICE);
  const p = await pullAs(t, 0);
  assert.equal(p.body.messages.length, 1);
  assert.equal(p.body.messages[0].email, ALICE, "a pulled envelope carries email");
  const rc = await postMessage(t.deps, ALICE, H.mac, receipt(s.body.message.id));
  assert.equal(rc.body.message.email, ALICE);
  const f = await feed(t.deps, ALICE, { mac_id: MAC });
  assert.deepEqual(f.body.messages.map((m) => [m.dir, m.email]), [["down", ALICE], ["up", ALICE]]);
});
test("section 14: every channel read runs through an index, feed and pull through the primary key", () => {
  const raw = new DatabaseSync(":memory:");
  for (const f of readdirSync(new URL("../migrations/", import.meta.url)).sort()) {
    raw.exec(readFileSync(new URL(`../migrations/${f}`, import.meta.url), "utf8"));
  }
  const seen = new Set();
  let audited = 0;
  for (const [sql, args] of PLANS) {
    if (!/channel_/.test(sql) || seen.has(sql)) continue;
    seen.add(sql);
    audited++;
    const plan = raw.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...args).map((r) => r.detail);
    const scans = plan.filter((d) => /^SCAN (m|c|k|p|channel_messages|channel_macs)\b/.test(d));
    assert.deepEqual(scans, [], `${sql}\n${plan.join("\n")}`);
    if (/m\.dir = 'down' AND m\.seq > \?4/.test(sql) || /m\.dir = 'up' AND m\.seq > \?3/.test(sql)) {
      assert.ok(plan.some((d) => /SEARCH m USING (PRIMARY KEY|INDEX sqlite_autoindex_channel_messages_1) \(email=\? AND mac_id=\? AND dir=\? AND seq>\?\)/.test(d)), plan.join("\n"));
    }
  }
  assert.ok(audited >= 6, `audited ${audited} channel reads`);
});
