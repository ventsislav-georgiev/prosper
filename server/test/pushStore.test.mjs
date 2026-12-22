import { test } from "node:test";
import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { sendApns, collapseId, LA_MAX_AGE_S, ROTATE_LEAD_S, RATE_PER_MIN } from "../src/pushLogic.mjs";
import {
  putToken as putTokenAs,
  deleteTokens,
  postSessions,
  runCron,
  purgeMacStatements,
  purgeAccountStatements,
  logoutStatements,
  sessionCleanupStatements,
  purgeMac,
  purgeAccount,
  logout,
  END_MAX,
} from "../src/pushStore.mjs";

// Every SQL text the store prepared in this file's tests: the #1022 plan audit at the end reads it.
const STORE_SQL = new Set();

// A D1 stand-in over node:sqlite, so the real SQL and migrations run. APNs is a fake
// fetch behind the real sendApns: nothing leaves the process.
function d1(db) {
  const make = (sql, args = []) => (STORE_SQL.add(sql), {
    bind: (...a) => make(sql, a),
    first: async () => {
      const r = db.prepare(sql).get(...args);
      return r ? { ...r } : null;
    },
    all: async () => ({ results: db.prepare(sql).all(...args).map((r) => ({ ...r })) }),
    run: async () => ({ meta: { changes: Number(db.prepare(sql).run(...args).changes) } }),
    // In a batch, D1 returns a SELECT's rows as results.
    runSync: () =>
      /^\s*SELECT/i.test(sql)
        ? { results: db.prepare(sql).all(...args).map((r) => ({ ...r })), meta: { changes: 0 } }
        : { results: [], meta: { changes: Number(db.prepare(sql).run(...args).changes) } },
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

const ALICE = "alice@example.com";
const BOB = "bob@example.com";
const MAC = "a".repeat(64);
const BOB_MAC = "b".repeat(64);
const PHONE = "3F2504E0-4F89-11D3-9A0C-0305E82C3301";
const PHONE2 = "9C2D4E11-0000-4000-8000-000000000002";
const tok = (c) => c.repeat(64);
const T0 = 1_800_000_000;
// The session token_hash each account posts under (sessions rows exist in setup).
const HASH = { [ALICE]: "a1".repeat(32), [BOB]: "b1".repeat(32) };
const putToken = (deps, email, body, hash = HASH[email]) => putTokenAs(deps, email, body, hash);

function setup() {
  const raw = new DatabaseSync(":memory:");
  for (const f of readdirSync(new URL("../migrations/", import.meta.url)).sort()) {
    raw.exec(readFileSync(new URL(`../migrations/${f}`, import.meta.url), "utf8"));
  }
  raw.prepare(`INSERT INTO devices VALUES (?, ?, ?, 0, 0)`).run(ALICE, MAC, "Studio");
  raw.prepare(`INSERT INTO devices VALUES (?, ?, ?, 0, 0)`).run(BOB, BOB_MAC, "Bob's Mac");
  for (const email of [ALICE, BOB]) {
    raw.prepare(`INSERT INTO sessions VALUES (?, ?, 0, 0, NULL)`).run(HASH[email], email);
  }
  const clock = { now: T0 };
  const answers = new Map(); // token -> {status, reason} | {hang: true} (answers only by aborting)
  const calls = [];
  const fetchFn = async (url, init) => {
    const token = url.split("/").pop();
    calls.push({ url, token, headers: init.headers, body: JSON.parse(init.body) });
    const a = answers.get(token) ?? { status: 200 };
    if (a.hang) return new Promise((_, reject) => init.signal?.addEventListener("abort", () => reject(init.signal.reason)));
    return new Response(a.status === 200 ? null : JSON.stringify({ reason: a.reason }), { status: a.status });
  };
  const pending = [];
  const deps = {
    db: d1(raw),
    send: (p) => sendApns(fetchFn, { jwt: "test-jwt", topic: "eu.illegible.prosperios", timeoutMs: 50 }, p),
    now: () => clock.now,
    defer: (p) => pending.push(p),
  };
  const settle = async () => {
    while (pending.length) await pending.shift();
  };
  const rows = (sql, ...a) => raw.prepare(sql).all(...a).map((r) => ({ ...r }));
  const takeCalls = () => calls.splice(0);
  return { raw, deps, clock, answers, settle, rows, takeCalls };
}

const sessions = (seq, list) => ({ mac_id: MAC, seq, sessions: list });
const S = (name, state, extra = {}) => ({ name, state, ...extra });

async function registerPhone(t, device = PHONE, c = "1") {
  assert.equal((await putToken(t.deps, ALICE, { device_id: device, kind: "alert", token: tok(c), env: "production" })).status, 204);
  assert.equal(
    (await putToken(t.deps, ALICE, { device_id: device, kind: "la_start", token: tok(String(Number(c) + 1)), env: "production" })).status,
    204,
  );
}

// ---- tokens -----------------------------------------------------------------

test("tokens: a phone install id needs no devices row; re-post replaces", async () => {
  const t = setup();
  const r = await putToken(t.deps, ALICE, { device_id: PHONE, kind: "alert", token: tok("1"), env: "production" });
  assert.equal(r.status, 204);
  await putToken(t.deps, ALICE, { device_id: PHONE, kind: "alert", token: tok("2"), env: "sandbox" });
  const got = t.rows(`SELECT email, device_id, kind, activity_id, token, env FROM push_tokens`);
  assert.deepEqual(got, [{ email: ALICE, device_id: PHONE, kind: "alert", activity_id: "", token: tok("2"), env: "sandbox" }]);
  assert.equal((await putToken(t.deps, ALICE, { device_id: "x", kind: "alert", token: tok("1"), env: "production" })).status, 400);
  assert.equal((await putToken(t.deps, ALICE, null)).status, 400);
});

test("tokens: la_update with a foreign or unknown mac_id is 403", async () => {
  const t = setup();
  const body = (mac_id) => ({ device_id: PHONE, kind: "la_update", token: tok("3"), env: "production", activity_id: "act-1", mac_id });
  assert.deepEqual(await putToken(t.deps, ALICE, body(BOB_MAC)), { status: 403, error: "forbidden" });
  assert.equal((await putToken(t.deps, ALICE, body("c".repeat(64)))).status, 403);
  assert.equal(t.rows(`SELECT * FROM push_tokens`).length, 0);
  assert.equal((await putToken(t.deps, ALICE, body(MAC))).status, 204);
  assert.equal((await putToken(t.deps, BOB, body(MAC))).status, 403, "Bob cannot watch Alice's Mac");
});

test("tokens: a newer activity replaces the phone's older card token for the same Mac", async () => {
  const t = setup();
  const la = (activity_id, c) => ({ device_id: PHONE, kind: "la_update", token: tok(c), env: "production", activity_id, mac_id: MAC });
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 1 }); // online, or the card is ended at once
  await putToken(t.deps, ALICE, la("act-1", "3"));
  await putToken(t.deps, ALICE, la("act-2", "4"));
  await t.settle();
  assert.deepEqual(
    t.rows(`SELECT activity_id, token FROM push_tokens WHERE kind = 'la_update'`),
    [{ activity_id: "act-2", token: tok("4") }],
  );
  const born = t.rows(`SELECT created_at FROM push_tokens WHERE kind = 'la_update'`)[0].created_at;
  t.clock.now += 3600;
  await putToken(t.deps, ALICE, la("act-2", "5")); // token rotation, same activity
  await t.settle();
  assert.deepEqual(t.rows(`SELECT token, created_at, updated_at FROM push_tokens WHERE kind = 'la_update'`), [
    { token: tok("5"), created_at: born, updated_at: t.clock.now },
  ]);
});

test("DELETE tokens: by activity, by kind, or every token of the phone; never another account", async () => {
  const t = setup();
  await registerPhone(t);
  await putToken(t.deps, BOB, { device_id: PHONE, kind: "alert", token: tok("9"), env: "production" });
  assert.equal((await deleteTokens(t.deps, ALICE, { device_id: PHONE, kind: "la_start" })).status, 204);
  assert.deepEqual(t.rows(`SELECT email, kind FROM push_tokens ORDER BY email`), [
    { email: ALICE, kind: "alert" },
    { email: BOB, kind: "alert" },
  ]);
  await deleteTokens(t.deps, ALICE, { device_id: PHONE });
  assert.deepEqual(t.rows(`SELECT email FROM push_tokens`), [{ email: BOB }]);
  assert.equal((await deleteTokens(t.deps, ALICE, { device_id: "bad" })).status, 400);
});

// ---- sessions ---------------------------------------------------------------

test("sessions: 403 for a Mac that is not an activated device of the account", async () => {
  const t = setup();
  assert.deepEqual(await postSessions(t.deps, ALICE, { mac_id: BOB_MAC, seq: 1, sessions: [] }), {
    status: 403,
    error: "forbidden",
  });
  assert.equal((await postSessions(t.deps, ALICE, { mac_id: "c".repeat(64), seq: 1 })).status, 403);
  assert.equal(t.rows(`SELECT * FROM push_macs`).length, 0);
  assert.equal((await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 1 })).status, 204);
});

test("sessions: 400 on a bad body, including the 20-session cap", async () => {
  const t = setup();
  const many = Array.from({ length: 21 }, (_, i) => S(`s${i}`, "idle"));
  assert.deepEqual(await postSessions(t.deps, ALICE, sessions(1, many)), { status: 400, error: "too_many_sessions" });
  assert.equal((await postSessions(t.deps, ALICE, sessions(1, [S("a", "busy")]))).status, 400);
  assert.equal((await postSessions(t.deps, ALICE, null)).status, 400);
});

test("sessions: a stale seq changes nothing", async () => {
  const t = setup();
  await postSessions(t.deps, ALICE, sessions(200, [S("a", "working")]));
  await postSessions(t.deps, ALICE, sessions(200, [S("a", "idle")]));
  await postSessions(t.deps, ALICE, sessions(150, [S("a", "idle")]));
  assert.deepEqual(t.rows(`SELECT seq, snapshot FROM push_macs`), [{ seq: 200, snapshot: JSON.stringify([S("a", "working")]) }]);
});

test("#1074: a stale seq (below or equal) answers 409 stale_seq with the stored seq; the accept path stays 204", async () => {
  const t = setup();
  assert.deepEqual(await postSessions(t.deps, ALICE, sessions(200, [S("a", "working")])), { status: 204 }, "first post");
  assert.deepEqual(await postSessions(t.deps, ALICE, sessions(150, [S("a", "idle")])), { status: 409, error: "stale_seq", seq: 200 });
  assert.deepEqual(await postSessions(t.deps, ALICE, sessions(200, [S("a", "idle")])), { status: 409, error: "stale_seq", seq: 200 }, "equal is stale");
  assert.deepEqual(await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 150, offline: true }), { status: 409, error: "stale_seq", seq: 200 }, "a stale offline too");
  assert.deepEqual(t.rows(`SELECT seq, online, snapshot FROM push_macs`), [{ seq: 200, online: 1, snapshot: JSON.stringify([S("a", "working")]) }]);
  // The new Mac jumps to stored + 1; an old Mac's later wall-clock post above it: both plain accepts.
  assert.deepEqual(await postSessions(t.deps, ALICE, sessions(201, [S("a", "idle")])), { status: 204 }, "the jump is accepted");
  assert.deepEqual(await postSessions(t.deps, ALICE, sessions(5000, [S("a", "working")])), { status: 204 }, "a later post too");
  assert.deepEqual(t.rows(`SELECT seq, snapshot FROM push_macs`), [{ seq: 5000, snapshot: JSON.stringify([S("a", "working")]) }]);
});

test("#1074: the stale answer carries the posting Mac's own stored seq, not another account's", async () => {
  const t = setup();
  await postSessions(t.deps, ALICE, sessions(200, [S("a", "working")]));
  assert.deepEqual(await postSessions(t.deps, BOB, { mac_id: BOB_MAC, seq: 100 }), { status: 204 }, "Bob's first post: no row, accepted");
  assert.deepEqual(await postSessions(t.deps, BOB, { mac_id: BOB_MAC, seq: 50 }), { status: 409, error: "stale_seq", seq: 100 }, "Bob's own stored seq, not Alice's");
});

test("sessions: 60 posts per Mac per minute, then 429", async () => {
  const t = setup();
  t.clock.now = 1_800_000_040; // 20 s left in this minute window
  for (let i = 1; i <= 60; i++) assert.equal((await postSessions(t.deps, ALICE, { mac_id: MAC, seq: i })).status, 204, `#${i}`);
  assert.deepEqual(await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 61 }), { status: 429, error: "rate_limited" });
  t.clock.now += 20; // next minute
  assert.equal((await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 62 })).status, 204);
});

// ---- end to end -------------------------------------------------------------

test("flow: start edge -> push-to-start; card token -> catch-up; blocked -> priority 10 + alert", async () => {
  const t = setup();
  await registerPhone(t);
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "idle")]));
  await t.settle();
  assert.deepEqual(t.takeCalls(), [], "idle only: nothing");

  t.clock.now += 10;
  await postSessions(t.deps, ALICE, sessions(2, [S("a", "working")]));
  await t.settle();
  let calls = t.takeCalls();
  assert.equal(calls.length, 1);
  assert.equal(calls[0].token, tok("2"), "push-to-start token");
  assert.equal(calls[0].headers["apns-topic"], "eu.illegible.prosperios.push-type.liveactivity");
  assert.equal(calls[0].headers["apns-push-type"], "liveactivity");
  assert.equal(calls[0].headers["apns-priority"], "5");
  assert.equal(calls[0].body.aps.event, "start");
  assert.equal(calls[0].body.aps.timestamp, t.clock.now);
  assert.equal(calls[0].body.aps["stale-date"], t.clock.now + 3600);
  assert.deepEqual(calls[0].body.aps.attributes, { mac_id: MAC, mac_name: "Studio" });
  assert.deepEqual(calls[0].body.aps["content-state"].counts, { blocked: 0, working: 1, idle: 0, done: 0 });

  // The phone registers the card's update token: it is caught up at once.
  t.clock.now += 5;
  await postSessions(t.deps, ALICE, sessions(3, [S("a", "working"), S("b", "idle")]));
  await putToken(t.deps, ALICE, { device_id: PHONE, kind: "la_update", token: tok("3"), env: "production", activity_id: "act-1", mac_id: MAC });
  await t.settle();
  calls = t.takeCalls();
  assert.equal(calls.length, 1);
  assert.equal(calls[0].token, tok("3"));
  assert.equal(calls[0].body.aps.event, "update");
  assert.equal(calls[0].body.aps["content-state"].counts.idle, 1, "the current state, not the start one");

  // A session enters blocked: urgent card update + one loud alert, no new start.
  t.clock.now += 70;
  await postSessions(t.deps, ALICE, sessions(4, [S("a", "working"), S("b", "blocked", { alias: "Fix it" })]));
  await t.settle();
  calls = t.takeCalls();
  const update = calls.find((c) => c.token === tok("3"));
  const alert = calls.find((c) => c.token === tok("1"));
  assert.equal(calls.length, 2, "a phone with a card gets no push-to-start");
  assert.equal(update.headers["apns-priority"], "10");
  assert.equal(update.body.aps.event, "update");
  assert.equal(alert.headers["apns-push-type"], "alert");
  assert.equal(alert.headers["apns-topic"], "eu.illegible.prosperios");
  assert.equal(alert.headers["apns-priority"], "10");
  assert.match(alert.headers["apns-collapse-id"], /^[0-9a-f]{32}$/);
  assert.deepEqual(alert.body, {
    aps: { alert: { title: "Studio", body: "Fix it needs you" }, sound: "default", "thread-id": MAC },
    mac_id: MAC,
    session: "b",
    more: 0,
  });
});

test("flow: a second phone without a card still gets push-to-start", async () => {
  const t = setup();
  await registerPhone(t, PHONE, "1");
  await registerPhone(t, PHONE2, "5");
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "idle")]));
  await putToken(t.deps, ALICE, { device_id: PHONE, kind: "la_update", token: tok("3"), env: "production", activity_id: "act-1", mac_id: MAC });
  await t.settle();
  t.takeCalls();
  await postSessions(t.deps, ALICE, sessions(2, [S("a", "working")]));
  await t.settle();
  const calls = t.takeCalls();
  assert.deepEqual(calls.map((c) => [c.token, c.body.aps.event]).sort(), [
    [tok("3"), "update"],
    [tok("6"), "start"],
  ]);
});

test("cleanup: 410 and 400 BadDeviceToken/DeviceTokenNotForTopic delete the token, other errors keep it", async () => {
  const t = setup();
  await registerPhone(t, PHONE, "1");
  await registerPhone(t, PHONE2, "5");
  await putToken(t.deps, ALICE, { device_id: "C0FFEE00-0000-4000-8000-000000000003", kind: "alert", token: tok("7"), env: "sandbox" });
  await putToken(t.deps, ALICE, { device_id: "C0FFEE00-0000-4000-8000-000000000004", kind: "alert", token: tok("8"), env: "sandbox" });
  t.answers.set(tok("1"), { status: 410, reason: "Unregistered" });
  t.answers.set(tok("5"), { status: 400, reason: "BadDeviceToken" });
  t.answers.set(tok("7"), { status: 400, reason: "DeviceTokenNotForTopic" });
  t.answers.set(tok("8"), { status: 500, reason: "InternalServerError" });
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "blocked")]));
  await t.settle();
  assert.equal(t.takeCalls().filter((c) => c.headers["apns-push-type"] === "alert").length, 4);
  assert.deepEqual(
    t.rows(`SELECT token FROM push_tokens WHERE kind = 'alert'`).map((r) => r.token),
    [tok("8")],
  );
});

test("cron: a Mac silent for 180 s lapses; its cards end online:false, dismissal +600", async () => {
  const t = setup();
  await registerPhone(t);
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await putToken(t.deps, ALICE, { device_id: PHONE, kind: "la_update", token: tok("3"), env: "production", activity_id: "act-1", mac_id: MAC });
  await t.settle();
  t.takeCalls();
  t.clock.now += 179;
  await runCron(t.deps);
  assert.deepEqual(t.takeCalls(), []);
  t.clock.now += 1;
  await runCron(t.deps);
  const calls = t.takeCalls();
  assert.equal(calls.length, 1);
  assert.equal(calls[0].body.aps.event, "end");
  assert.equal(calls[0].body.aps["dismissal-date"], t.clock.now + 600);
  assert.equal(calls[0].body.aps["content-state"].online, false);
  assert.deepEqual(calls[0].body.aps["content-state"].sessions, []);
  assert.deepEqual(t.rows(`SELECT online, snapshot FROM push_macs`), [{ online: 0, snapshot: "[]" }]);
  assert.equal(t.rows(`SELECT * FROM push_tokens WHERE kind = 'la_update'`).length, 0);
  await runCron(t.deps);
  assert.deepEqual(t.takeCalls(), [], "once");
});

test("offline post ends the cards at once", async () => {
  const t = setup();
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await putToken(t.deps, ALICE, { device_id: PHONE, kind: "la_update", token: tok("3"), env: "production", activity_id: "act-1", mac_id: MAC });
  await t.settle();
  t.takeCalls();
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 2, offline: true });
  await t.settle();
  const [c] = t.takeCalls();
  assert.equal(c.body.aps.event, "end");
  assert.equal(c.body.aps["content-state"].online, false);
  assert.equal(c.body.aps["dismissal-date"], t.clock.now + 600);
  assert.deepEqual(t.rows(`SELECT kind, activity_id FROM push_tokens`), [{ kind: "la_ended", activity_id: "act-1" }], "no card; the ended one's token kept (#1939)");
});

// #1939: a Mac restart (offline post, then the start edge) must leave ONE card on the phone. The
// offline end APNs took may never have been applied (lost while the phone slept), so the old card
// can still be up when the new one registers: it gets its end again then, and only then.
const relaunchCard = (activity_id, c) => ({ device_id: PHONE, kind: "la_update", token: tok(c), env: "production", activity_id, mac_id: MAC });
const sentLA = (t) => t.takeCalls().map((c) => [c.token[0], c.body.aps.event]);

test("#1939: restart with an offline post: the old card is ended again when the new one registers; one card left", async () => {
  const t = setup();
  await registerPhone(t); // alert 1, la_start 2
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await putToken(t.deps, ALICE, relaunchCard("act-old", "3"));
  await t.settle();
  t.takeCalls();
  t.clock.now += 10;
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 2, offline: true }); // quit
  await t.settle();
  assert.deepEqual(sentLA(t), [["3", "end"]], "the offline end; APNs says ok");
  t.clock.now += 70; // past START_GAP_S
  await postSessions(t.deps, ALICE, sessions(3, [S("a", "working")])); // the relaunch's first post
  await t.settle();
  assert.deepEqual(sentLA(t), [["2", "start"]], "the start edge push-starts the new card, nothing else yet");
  await putToken(t.deps, ALICE, relaunchCard("act-new", "4")); // the new card registers
  await t.settle();
  const calls = t.takeCalls();
  const end = calls.find((c) => c.token === tok("3"));
  assert.deepEqual(calls.map((c) => [c.token[0], c.body.aps.event]).sort(), [["3", "end"], ["4", "update"]]);
  assert.equal(end.body.aps["dismissal-date"], t.clock.now, "the old card goes now");
  assert.equal(end.body.aps.timestamp, t.clock.now);
  assert.deepEqual(t.rows(`SELECT kind, activity_id FROM push_tokens WHERE kind LIKE 'la_%' AND kind != 'la_start'`), [
    { kind: "la_update", activity_id: "act-new" },
  ]);
  // Later updates reach only the new card; the old one is never sent again.
  t.clock.now += 30;
  await postSessions(t.deps, ALICE, sessions(4, [S("a", "idle")]));
  await t.settle();
  assert.deepEqual(sentLA(t), [["4", "update"]]);
});

test("#1941: a rotating re-post leaves an older la_ended row alone; the next registration ends it", async () => {
  const t = setup();
  await waiting(t); // act-<PHONE>-<MAC> is rotating out: its la_expired row waits
  insertCard(t, [ALICE, PHONE, "la_ended", "act-frozen", MAC, "6", HASH[ALICE]]);
  await putToken(t.deps, ALICE, { ...cardBody(PHONE, MAC, "9"), env: "sandbox" }); // the rotating card re-posts with a new token
  await t.settle();
  assert.deepEqual(sent(t), [], "no end yet, no catch-up");
  assert.deepEqual(t.rows(`SELECT activity_id FROM push_tokens WHERE kind = 'la_ended'`), [{ activity_id: "act-frozen" }], "the row is kept, not dropped unended");
  await putToken(t.deps, ALICE, { ...cardBody(PHONE, MAC, "5"), activity_id: "act-new" }); // the new card registers
  await t.settle();
  assert.deepEqual(sent(t).sort(), [[tok("5"), "update"], [tok("6"), "end"]].sort(), "the frozen card ends now");
  assert.equal(t.rows(`SELECT * FROM push_tokens WHERE kind = 'la_ended'`).length, 0);
});

test("#1939: quick relaunch with no offline post (Sparkle): the card just stays, no start, no end", async () => {
  const t = setup();
  await registerPhone(t);
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await putToken(t.deps, ALICE, relaunchCard("act-1", "3"));
  await t.settle();
  t.takeCalls();
  t.clock.now += 90; // the quit posted nothing; the new process posts within the 180 s lapse
  await postSessions(t.deps, ALICE, sessions(2, [S("a", "working")]));
  await runCron(t.deps);
  await t.settle();
  assert.deepEqual(sentLA(t), [], "same list: nothing to send, no push-to-start");
  t.clock.now += 5;
  await postSessions(t.deps, ALICE, sessions(3, [S("a", "idle")])); // then, the first island list comes up idle
  t.clock.now += 5;
  await postSessions(t.deps, ALICE, sessions(4, [S("a", "working")])); // and working again: a start edge
  await t.settle();
  assert.deepEqual(sentLA(t), [["3", "update"], ["3", "update"]], "both go to the one card; the phone holding it gets no start");
  assert.deepEqual(t.rows(`SELECT kind, activity_id FROM push_tokens WHERE kind IN ('la_update', 'la_ended')`), [
    { kind: "la_update", activity_id: "act-1" },
  ]);
});

test("#1939: the la_ended card re-posting is a card again, unended; a dismissal or the 8 h prune takes an la_ended row", async () => {
  const t = setup();
  await registerPhone(t);
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await putToken(t.deps, ALICE, relaunchCard("act-1", "3"));
  await t.settle();
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 2, offline: true });
  await t.settle();
  t.takeCalls();
  // The phone never applied the end and re-posts the card's token (an app launch): it is the card.
  await putToken(t.deps, ALICE, relaunchCard("act-1", "3"));
  await t.settle();
  assert.deepEqual(sentLA(t), [["3", "end"]], "the Mac is offline: catch-up ends it, as before; no extra end");
  t.clock.now += 70;
  await postSessions(t.deps, ALICE, sessions(3, [S("a", "working")]));
  await t.settle();
  assert.deepEqual(sentLA(t), [["2", "start"]]);
  // The phone's own dismissal of an la_ended card (kind la_update DELETE) takes the row: nothing to re-end.
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 4, offline: true });
  await putToken(t.deps, ALICE, relaunchCard("act-2", "4"));
  await t.settle();
  t.takeCalls();
  assert.equal(t.rows(`SELECT * FROM push_tokens WHERE kind = 'la_ended'`).length, 0, "act-2 registered while offline: ended and dropped by catch-up");
  await postSessions(t.deps, ALICE, sessions(5, [S("a", "working")]));
  await putToken(t.deps, ALICE, relaunchCard("act-3", "5"));
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 6, offline: true });
  await t.settle();
  assert.deepEqual(t.rows(`SELECT activity_id FROM push_tokens WHERE kind = 'la_ended'`), [{ activity_id: "act-3" }]);
  await deleteTokens(t.deps, ALICE, { device_id: PHONE, kind: "la_update", activity_id: "act-3" });
  assert.equal(t.rows(`SELECT * FROM push_tokens WHERE kind = 'la_ended'`).length, 0, "a dismissal takes it");
  await postSessions(t.deps, ALICE, sessions(7, [S("a", "working")]));
  await putToken(t.deps, ALICE, relaunchCard("act-4", "6"));
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 8, offline: true });
  await t.settle();
  const born = t.rows(`SELECT created_at FROM push_tokens WHERE kind = 'la_ended'`)[0].created_at;
  await t.deps.db.batch(sessionCleanupStatements(t.deps.db, born + LA_MAX_AGE_S - 1));
  assert.equal(t.rows(`SELECT * FROM push_tokens WHERE kind = 'la_ended'`).length, 1, "under 8 h: kept");
  await t.deps.db.batch(sessionCleanupStatements(t.deps.db, born + LA_MAX_AGE_S));
  assert.equal(t.rows(`SELECT * FROM push_tokens WHERE kind = 'la_ended'`).length, 0, "at 8 h: iOS has ended it, the row goes");
  assert.equal(t.rows(`SELECT * FROM push_tokens WHERE kind = 'la_start'`).length, 1, "nothing else goes");
});

test("cron: idle for 10 min ends the card now; a live card is re-pushed every 50 min (#766)", async () => {
  const t = setup();
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await putToken(t.deps, ALICE, { device_id: PHONE, kind: "la_update", token: tok("3"), env: "production", activity_id: "act-1", mac_id: MAC });
  await t.settle();
  t.takeCalls();
  const beat = async (seq) => postSessions(t.deps, ALICE, { mac_id: MAC, seq });
  for (let s = 2; s <= 50; s++) {
    t.clock.now += 59; // a heartbeat a minute, the cron after each: no re-push for 49 min
    await beat(s);
    await runCron(t.deps);
  }
  assert.deepEqual(t.takeCalls(), []);
  t.clock.now += 3000 - 49 * 59;
  await runCron(t.deps);
  let calls = t.takeCalls();
  assert.equal(calls.length, 1);
  assert.equal(calls[0].body.aps.event, "update");
  assert.equal(calls[0].headers["apns-priority"], "5");
  assert.equal(calls[0].body.aps["stale-date"], t.clock.now + 3600);

  await postSessions(t.deps, ALICE, sessions(51, [S("a", "idle")]));
  await t.settle();
  t.takeCalls();
  const idleAt = t.clock.now;
  for (let s = 52; t.clock.now < idleAt + 599; s++) {
    t.clock.now += 60;
    if (t.clock.now >= idleAt + 600) t.clock.now = idleAt + 599;
    await beat(s);
    await runCron(t.deps);
  }
  assert.deepEqual(t.takeCalls().map((c) => c.body.aps.event).filter((e) => e === "end"), []);
  t.clock.now = idleAt + 600;
  await runCron(t.deps);
  calls = t.takeCalls();
  assert.equal(calls.length, 1);
  assert.equal(calls[0].body.aps.event, "end");
  assert.equal(calls[0].body.aps["dismissal-date"], t.clock.now);
  assert.equal(calls[0].body.aps["content-state"].online, true);
  assert.deepEqual(t.rows(`SELECT kind FROM push_tokens`), [{ kind: "la_ended" }], "no card; the ended one's token kept (#1939)");
});

test("cron: a card token near iOS's 8 h limit is rotated out, so the next edge can start a card", async () => {
  const t = setup();
  await registerPhone(t);
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "idle")]));
  await putToken(t.deps, ALICE, { device_id: PHONE, kind: "la_update", token: tok("3"), env: "production", activity_id: "act-1", mac_id: MAC });
  await t.settle();
  // The activity began 7 h 50 min minus 1 s ago (a token rotation keeps created_at).
  t.raw.prepare(`UPDATE push_tokens SET created_at = ? WHERE kind = 'la_update'`).run(t.clock.now - (LA_MAX_AGE_S - ROTATE_LEAD_S) + 1);
  await runCron(t.deps);
  assert.equal(t.rows(`SELECT * FROM push_tokens WHERE kind = 'la_update'`).length, 1);
  t.raw.prepare(`UPDATE push_tokens SET created_at = ? WHERE kind = 'la_update'`).run(t.clock.now - (LA_MAX_AGE_S - ROTATE_LEAD_S));
  await runCron(t.deps);
  assert.equal(t.rows(`SELECT * FROM push_tokens WHERE kind = 'la_update'`).length, 0);
  t.takeCalls();
  await postSessions(t.deps, ALICE, sessions(2, [S("a", "working")]));
  await t.settle();
  assert.deepEqual(t.takeCalls().map((c) => c.body.aps.event), ["start"]);
});

test("a card registered while the Mac is offline ends at once (absent, never stale)", async () => {
  const t = setup();
  await putToken(t.deps, ALICE, { device_id: PHONE, kind: "la_update", token: tok("3"), env: "production", activity_id: "act-1", mac_id: MAC });
  await t.settle();
  const [c] = t.takeCalls();
  assert.equal(c.body.aps.event, "end");
  assert.equal(c.body.aps["content-state"].online, false);
  assert.equal(t.rows(`SELECT * FROM push_tokens`).length, 0);
});

// ---- purges -----------------------------------------------------------------

test("purges: deleteDevice drops the Mac's row and its cards; deleteAccount drops everything of the email", async () => {
  const t = setup();
  await registerPhone(t);
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "idle")]));
  await postSessions(t.deps, BOB, { mac_id: BOB_MAC, seq: 1 });
  await putToken(t.deps, ALICE, { device_id: PHONE, kind: "la_update", token: tok("3"), env: "production", activity_id: "act-1", mac_id: MAC });
  await putToken(t.deps, BOB, { device_id: PHONE2, kind: "alert", token: tok("9"), env: "production" });
  await t.settle();
  await t.deps.db.batch(purgeMacStatements(t.deps.db, ALICE, MAC));
  assert.deepEqual(t.rows(`SELECT email FROM push_macs`), [{ email: BOB }]);
  assert.deepEqual(t.rows(`SELECT email, kind FROM push_tokens ORDER BY email, kind`), [
    { email: ALICE, kind: "alert" },
    { email: ALICE, kind: "la_start" },
    { email: BOB, kind: "alert" },
  ]);
  await t.deps.db.batch(purgeAccountStatements(t.deps.db, ALICE));
  assert.deepEqual(t.rows(`SELECT email FROM push_tokens`), [{ email: BOB }]);
  assert.deepEqual(t.rows(`SELECT email FROM push_macs`), [{ email: BOB }]);
});

// ---- #524: QA #357 hardening ------------------------------------------------

const phoneId = (i) => `PHONE-${String(i).padStart(4, "0")}`;
const alertBody = (device_id, c = "1") => ({ device_id, kind: "alert", token: tok(c), env: "production" });
const cardBody = (device_id, mac_id, c = "3") => ({ device_id, kind: "la_update", token: tok(c), env: "production", activity_id: `act-${device_id}-${mac_id.slice(0, 4)}`, mac_id });
const phones = (t, email = ALICE) =>
  t.rows(`SELECT DISTINCT device_id FROM push_tokens WHERE email = ? ORDER BY device_id`, email).map((r) => r.device_id);

test("M1: at most 10 install ids per account; an 11th evicts the least recently updated with all its rows", async () => {
  const t = setup();
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "idle")])); // online, so a card is kept
  for (let i = 1; i <= 10; i++) {
    t.clock.now += 1;
    await registerPhone(t, phoneId(i));
    if (i === 2) await putToken(t.deps, ALICE, cardBody(phoneId(2), MAC));
  }
  t.clock.now += 1;
  await putToken(t.deps, ALICE, alertBody(phoneId(1), "7")); // phone 1 is used again: phone 2 is now the oldest
  await putToken(t.deps, BOB, alertBody(phoneId(99)));
  await t.settle();
  t.clock.now += 1;
  await putToken(t.deps, ALICE, alertBody(phoneId(1), "8")); // a known phone at the cap evicts nobody
  assert.equal(phones(t).length, 10);
  t.clock.now += 1;
  assert.equal((await putToken(t.deps, ALICE, alertBody(phoneId(11)))).status, 204);
  const left = phones(t);
  assert.equal(left.length, 10);
  assert.ok(left.includes(phoneId(11)), "the new phone always gets in");
  assert.ok(left.includes(phoneId(1)), "recently updated: kept");
  assert.ok(!left.includes(phoneId(2)), "least recently updated: evicted");
  assert.deepEqual(t.rows(`SELECT kind FROM push_tokens WHERE device_id = ?`, phoneId(2)), [], "alert, la_start and its card all go");
  assert.deepEqual(phones(t, BOB), [phoneId(99)], "another account is untouched");
});

test("M1: a new phone in the same second as the others still gets in", async () => {
  const t = setup();
  for (let i = 1; i <= 10; i++) await putToken(t.deps, ALICE, alertBody(phoneId(i)));
  await putToken(t.deps, ALICE, alertBody("0000-first-by-name"));
  const left = phones(t);
  assert.equal(left.length, 10);
  assert.ok(left.includes("0000-first-by-name"));
});

test("M1 (QA probe): an install-id flood leaves 10 phones and the cron run within its send budget", async () => {
  const t = setup();
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  for (let i = 1; i <= 1000; i++) {
    t.clock.now += 1;
    await putToken(t.deps, ALICE, cardBody(phoneId(i), MAC, "3"));
  }
  await t.settle();
  assert.deepEqual(phones(t), Array.from({ length: 10 }, (_, i) => phoneId(991 + i)));
  t.takeCalls();
  t.clock.now += 600; // lapse
  await runCron(t.deps);
  assert.equal(t.takeCalls().length, 10, "one end per surviving card");
});

test("M1: the cron stays within its budget per run, lapses oldest first; the rest runs next minute", async () => {
  const t = setup();
  const macs = ["1", "2", "3", "4"].map((c) => c.repeat(64));
  for (const m of macs) t.raw.prepare(`INSERT INTO devices VALUES (?, ?, ?, 0, 0)`).run(ALICE, m, "Mac");
  // Mac k last posted at T0 + 10k; three phones hold a card on each.
  for (const [k, m] of macs.entries()) {
    t.clock.now = T0 + 10 * k;
    await postSessions(t.deps, ALICE, { mac_id: m, seq: 1, sessions: [S("a", "working")] });
    for (const ph of [PHONE, PHONE2, phoneId(3)]) await putToken(t.deps, ALICE, cardBody(ph, m, String(k + 1)));
  }
  await t.settle();
  t.takeCalls();
  t.deps.budget = 12; // a lapse with 3 cards costs 3 sends + 3 queries
  t.clock.now = T0 + 300; // every Mac lapsed
  const ended = async () => {
    await runCron(t.deps);
    const calls = t.takeCalls();
    assert.ok(calls.length <= 6, `${calls.length} sends`);
    return [...new Set(calls.map((c) => c.token[0]))].sort();
  };
  assert.deepEqual(await ended(), ["1", "2"], "the two oldest lapses (3 sends each)");
  assert.deepEqual(t.rows(`SELECT online FROM push_macs ORDER BY mac_id`).map((r) => r.online), [0, 0, 1, 1]);
  t.clock.now += 60;
  assert.deepEqual(await ended(), ["3", "4"]);
  assert.deepEqual(await ended(), []);
});

test("L1: a token carries its session; logout and the daily cleanup take it, other sessions' rows stay", async () => {
  const t = setup();
  const second = "c1".repeat(32);
  t.raw.prepare(`INSERT INTO sessions VALUES (?, ?, 0, 0, ?)`).run(second, ALICE, T0 + 100);
  await registerPhone(t, PHONE); // Alice, session HASH[ALICE]
  await putToken(t.deps, ALICE, alertBody(PHONE2, "5"), second);
  await putToken(t.deps, BOB, alertBody(PHONE, "9"));
  const hashes = () => t.rows(`SELECT device_id, kind, token_hash FROM push_tokens WHERE email = ? ORDER BY device_id, kind`, ALICE);
  assert.deepEqual(hashes(), [
    { device_id: PHONE, kind: "alert", token_hash: HASH[ALICE] },
    { device_id: PHONE, kind: "la_start", token_hash: HASH[ALICE] },
    { device_id: PHONE2, kind: "alert", token_hash: second },
  ]);
  // A re-post from a new session moves the row to it.
  await putToken(t.deps, ALICE, alertBody(PHONE, "1"), second);
  assert.equal(hashes()[0].token_hash, second);
  await t.deps.db.batch(logoutStatements(t.deps.db, HASH[ALICE]));
  assert.deepEqual(hashes().map((r) => [r.device_id, r.kind]), [[PHONE, "alert"], [PHONE2, "alert"]], "la_start of the old session went");
  assert.deepEqual(t.rows(`SELECT token_hash FROM sessions ORDER BY token_hash`).map((r) => r.token_hash), [HASH[BOB], second].sort());
  assert.equal(t.rows(`SELECT * FROM push_tokens WHERE email = ?`, BOB).length, 1, "Bob untouched");

  // Daily cleanup: the second session has expired; a pre-0007 row ('' hash) has no session either.
  t.raw.prepare(`INSERT INTO push_tokens (email, device_id, kind, activity_id, token, env, created_at, updated_at)
    VALUES (?, 'LEGACY-PHONE', 'alert', '', ?, 'production', 0, 0)`).run(BOB, tok("6"));
  await t.deps.db.batch(sessionCleanupStatements(t.deps.db, T0 + 101));
  assert.deepEqual(hashes(), []);
  assert.deepEqual(t.rows(`SELECT device_id, token_hash FROM push_tokens`), [{ device_id: PHONE, token_hash: HASH[BOB] }]);
  assert.deepEqual(t.rows(`SELECT token_hash FROM sessions`), [{ token_hash: HASH[BOB] }], "a non-expiring session stays");
  await t.deps.db.batch(sessionCleanupStatements(t.deps.db, T0 + 100));
  assert.equal(t.rows(`SELECT * FROM push_tokens`).length, 1, "expires_at = now is not expired yet");
});

test("L2 (QA probe): a seq of 9e12 is a 400 and stores nothing; the Mac keeps posting", async () => {
  const t = setup();
  assert.deepEqual(await postSessions(t.deps, ALICE, sessions(9_000_000_000_000, [S("a", "idle")])), { status: 400, error: "invalid_seq" });
  assert.deepEqual(await postSessions(t.deps, ALICE, sessions(T0 * 1000 + 3600_000 + 1, [])), { status: 400, error: "invalid_seq" });
  assert.equal(t.rows(`SELECT * FROM push_macs`).length, 0);
  assert.equal((await postSessions(t.deps, ALICE, sessions(T0 * 1000 + 3600_000, [S("a", "idle")]))).status, 204);
  assert.equal((await postSessions(t.deps, ALICE, sessions(T0 * 1000 + 3600_001, []))).status, 400);
});

test("L3 (QA probe): bidi names are a 400; the Mac name has the class stripped in the payload", async () => {
  const t = setup();
  for (const ch of ["‮", "⁦", "\u0085", " ", "﻿"]) {
    assert.deepEqual(await postSessions(t.deps, ALICE, sessions(1, [S(`ab${ch}cd`, "blocked")])), { status: 400, error: "invalid_session" });
    assert.equal((await postSessions(t.deps, ALICE, sessions(1, [S("a", "blocked", { alias: `x${ch}` })]))).status, 400);
  }
  t.raw.prepare(`UPDATE devices SET name = ? WHERE device_id = ?`).run("‮Stu⁦dio\u0085", MAC);
  await registerPhone(t);
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "blocked")]));
  await t.settle();
  const calls = t.takeCalls();
  assert.equal(calls.find((c) => c.body.aps.event === "start").body.aps.attributes.mac_name, "Studio");
  assert.equal(calls.find((c) => c.headers["apns-push-type"] === "alert").body.aps.alert.title, "Studio");
});

test("L4 (QA probe): blocked across a lapse alerts once; the return pushes a start, no second alert", async () => {
  const t = setup();
  await registerPhone(t);
  await postSessions(t.deps, ALICE, sessions(1, [S("s", "idle")])); // the row exists: later posts update it
  t.clock.now += 10;
  await postSessions(t.deps, ALICE, sessions(2, [S("s", "blocked")]));
  await t.settle();
  const kinds = () => t.takeCalls().map((c) => (c.headers["apns-push-type"] === "alert" ? "alert" : c.body.aps.event)).sort();
  assert.deepEqual(kinds(), ["alert", "start"]);
  t.clock.now += 180;
  await runCron(t.deps);
  assert.equal(t.rows(`SELECT online FROM push_macs`)[0].online, 0);
  t.clock.now += 60;
  await postSessions(t.deps, ALICE, sessions(3, [S("s", "blocked")]));
  await t.settle();
  assert.deepEqual(kinds(), ["start"]);
  assert.equal(t.rows(`SELECT blocked FROM push_macs`)[0].blocked, `["s"]`);
});

// Lands `hook` between a statement's load and its write: the first `times` statements
// whose SQL contains `marker` await hook() before they run.
function interpose(t, marker, hook, times = 1) {
  const db = t.deps.db;
  let left = times;
  const wrap = (st) => ({
    ...st,
    bind: (...a) => wrap(st.bind(...a)),
    run: async () => {
      if (left > 0) {
        left--;
        await hook();
      }
      return st.run();
    },
  });
  t.deps.db = { ...db, prepare: (sql) => (left > 0 && sql.includes(marker) ? wrap(db.prepare(sql)) : db.prepare(sql)) };
}

test("L5: a lapse landing between a post's load and its upsert is not overwritten; the post re-reduces", async () => {
  const t = setup();
  await registerPhone(t);
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await putToken(t.deps, ALICE, cardBody(PHONE, MAC));
  await t.settle();
  t.takeCalls();
  t.clock.now += 180;
  interpose(t, "INSERT INTO push_macs", () => runCron(t.deps));
  await postSessions(t.deps, ALICE, sessions(2, [S("a", "working")]));
  await t.settle();
  const calls = t.takeCalls();
  assert.deepEqual(calls.map((c) => [c.token, c.body.aps.event]), [[tok("3"), "end"], [tok("2"), "start"]], "lapse ended the card; the post started a new one");
  assert.deepEqual(t.rows(`SELECT seq, online, snapshot, rev FROM push_macs`), [
    { seq: 2, online: 1, snapshot: JSON.stringify([S("a", "working")]), rev: 3 },
  ]);
});

test("L5: a post landing between the cron's load and its update wins; the cron does nothing", async () => {
  const t = setup();
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await putToken(t.deps, ALICE, cardBody(PHONE, MAC));
  await t.settle();
  t.takeCalls();
  t.clock.now += 180;
  interpose(t, "UPDATE push_macs SET online", () => postSessions(t.deps, ALICE, sessions(2, [S("a", "working")])));
  await runCron(t.deps);
  await t.settle();
  assert.deepEqual(t.takeCalls(), [], "no end for a Mac that just posted");
  assert.deepEqual(t.rows(`SELECT online, last_seen FROM push_macs`), [{ online: 1, last_seen: t.clock.now }]);
  assert.equal(t.rows(`SELECT * FROM push_tokens WHERE kind = 'la_update'`).length, 1, "the card stays");
});

test("L5: a newer seq landing between a post's load and its upsert is not overwritten", async () => {
  const t = setup();
  await registerPhone(t);
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await t.settle();
  t.takeCalls();
  interpose(t, "INSERT INTO push_macs", () => postSessions(t.deps, ALICE, sessions(3, [S("a", "blocked")])));
  await postSessions(t.deps, ALICE, sessions(2, [S("a", "idle")]));
  await t.settle();
  assert.deepEqual(t.rows(`SELECT seq, snapshot FROM push_macs`), [{ seq: 3, snapshot: JSON.stringify([S("a", "blocked")]) }]);
  assert.equal(t.takeCalls().filter((c) => c.headers["apns-push-type"] === "alert").length, 1, "only the seq 3 post pushed");
});

test("L5: a post that loses the rev race twice is a 503 busy, writes and sends nothing", async () => {
  const t = setup();
  await registerPhone(t);
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await t.settle();
  t.takeCalls();
  const bump = async () => t.raw.prepare(`UPDATE push_macs SET rev = rev + 1 WHERE mac_id = ?`).run(MAC);
  interpose(t, "INSERT INTO push_macs", bump, 2); // a concurrent writer before each upsert
  assert.deepEqual(await postSessions(t.deps, ALICE, sessions(2, [S("a", "blocked")])), { status: 503, error: "busy" });
  await t.settle();
  assert.deepEqual(t.takeCalls(), []);
  assert.deepEqual(t.rows(`SELECT seq, rev FROM push_macs`), [{ seq: 1, rev: 3 }]);
  // The Mac's retry goes through.
  assert.equal((await postSessions(t.deps, ALICE, sessions(3, [S("a", "blocked")]))).status, 204);
  await t.settle();
  assert.equal(t.takeCalls().filter((c) => c.headers["apns-push-type"] === "alert").length, 1);
});

// ---- #524 round 2: the free plan's 50 subrequests per invocation -------------

// Counts what Cloudflare counts: each statement run (first/all/run), each batch call
// and each APNs send.
function countSubrequests(t) {
  const n = { d1: 0, apns: 0 };
  const { db, send } = t.deps;
  const wrap = (st) => ({
    ...st,
    bind: (...a) => wrap(st.bind(...a)),
    first: () => (n.d1++, st.first()),
    all: () => (n.d1++, st.all()),
    run: () => (n.d1++, st.run()),
  });
  t.deps.db = { prepare: (sql) => wrap(db.prepare(sql)), batch: (stmts) => (n.d1++, db.batch(stmts)) };
  t.deps.send = (p) => (n.apns++, send(p));
  return n;
}

const SESSION_CHECK = 2; // requireSession: the session SELECT and its last_seen UPDATE

test("worst-case post: 10 phones, 20 sessions entering blocked, a retry and a drop stay within 50 subrequests", async () => {
  const t = setup();
  const MAC2 = "2".repeat(64);
  t.raw.prepare(`INSERT INTO devices VALUES (?, ?, ?, 0, 0)`).run(ALICE, MAC2, "Other");
  const twenty = (state) => Array.from({ length: 20 }, (_, i) => S(`s${String(i).padStart(2, "0")}`, state));
  await postSessions(t.deps, ALICE, { mac_id: MAC2, seq: 1, sessions: [S("x", "working")] });
  await postSessions(t.deps, ALICE, sessions(1, twenty("working")));
  for (let i = 1; i <= 10; i++) {
    const c = String(i % 10);
    await putToken(t.deps, ALICE, alertBody(phoneId(i), c));
    await putToken(t.deps, ALICE, { device_id: phoneId(i), kind: "la_start", token: tok(c) + "1", env: "production" });
    await putToken(t.deps, ALICE, cardBody(phoneId(i), MAC2, c + "2"));
    if (i <= 5) await putToken(t.deps, ALICE, cardBody(phoneId(i), MAC, c + "3")); // half hold a card on this Mac
  }
  await t.settle();
  t.takeCalls();
  t.answers.set(tok("1"), { status: 410, reason: "Unregistered" }); // phone 1's alert token is dead
  t.clock.now += 61;
  const n = countSubrequests(t);
  interpose(t, "INSERT INTO push_macs", async () => {
    t.raw.prepare(`UPDATE push_macs SET rev = rev + 1 WHERE mac_id = ?`).run(MAC); // a concurrent writer: one retry
  });
  assert.equal((await postSessions(t.deps, ALICE, sessions(2, twenty("blocked")))).status, 204);
  await t.settle();
  const calls = t.takeCalls();
  const alerts = calls.filter((c) => c.headers["apns-push-type"] === "alert");
  assert.equal(alerts.length, 10, "one alert per phone");
  assert.equal(alerts[0].body.aps.alert.body, "s00 and 19 more need you");
  assert.deepEqual(calls.filter((c) => c.body.aps?.event === "update").length, 5);
  assert.deepEqual(calls.filter((c) => c.body.aps?.event === "start").length, 5);
  assert.equal(n.apns, 20);
  assert.equal(n.d1, 9, "device, 2 x (load, upsert), card/start/alert SELECTs, one drop batch");
  assert.ok(n.d1 + n.apns + SESSION_CHECK <= 50, `${n.d1} + ${n.apns} + ${SESSION_CHECK}`);
  assert.equal(t.rows(`SELECT * FROM push_tokens WHERE kind = 'alert' AND device_id = ?`, phoneId(1)).length, 0, "the drop ran");
});

test("aggregate alert: body under the first in card order, userInfo session = that name, collapse-id per Mac", async () => {
  const t = setup();
  await registerPhone(t, PHONE, "1");
  await registerPhone(t, PHONE2, "5");
  await postSessions(t.deps, ALICE, sessions(1, [S("z", "working"), S("b", "working")]));
  await t.settle();
  t.takeCalls();
  t.clock.now += 10;
  await postSessions(t.deps, ALICE, sessions(2, [S("z", "blocked"), S("b", "blocked", { alias: "Fix it" })]));
  await t.settle();
  const alerts = t.takeCalls().filter((c) => c.headers["apns-push-type"] === "alert");
  assert.deepEqual(alerts.map((c) => c.token).sort(), [tok("1"), tok("5")]);
  for (const a of alerts) {
    assert.deepEqual(a.body, {
      aps: { alert: { title: "Studio", body: "Fix it and 1 more need you" }, sound: "default", "thread-id": MAC },
      mac_id: MAC,
      session: "b",
      more: 1,
    });
    assert.equal(a.headers["apns-collapse-id"], await collapseId(MAC));
  }
  // A single one keeps its own collapse-id.
  t.clock.now += 200;
  await postSessions(t.deps, ALICE, sessions(3, [S("z", "working"), S("b", "blocked", { alias: "Fix it" })]));
  await postSessions(t.deps, ALICE, sessions(4, [S("z", "blocked"), S("b", "blocked", { alias: "Fix it" })]));
  await t.settle();
  const [single] = t.takeCalls().filter((c) => c.headers["apns-push-type"] === "alert");
  assert.equal(single.body.aps.alert.body, "z needs you");
  assert.equal(single.headers["apns-collapse-id"], await collapseId(MAC, "z"));
});

test("cron over many Macs: subrequests stay within PUSH_CRON_BUDGET + 2; the rest lapses next minute", async () => {
  const t = setup();
  const macs = Array.from({ length: 20 }, (_, i) => `${String(i).padStart(2, "0")}`.repeat(32));
  for (const [k, m] of macs.entries()) {
    t.raw.prepare(`INSERT INTO devices VALUES (?, ?, ?, 0, 0)`).run(ALICE, m, "Mac");
    t.clock.now = T0 + k;
    await postSessions(t.deps, ALICE, { mac_id: m, seq: 1, sessions: [S("a", "working")] });
    if (k % 4 !== 3) for (const ph of [PHONE, PHONE2, phoneId(3)]) await putToken(t.deps, ALICE, cardBody(ph, m, "3"));
  }
  await t.settle();
  t.takeCalls();
  t.clock.now = T0 + 600; // all 20 lapsed; 15 with 3 cards, 5 with none
  const left = () => t.rows(`SELECT COUNT(*) AS n FROM push_macs WHERE online = 1`)[0].n;
  const base = t.deps;
  let runs = 0;
  while (left() > 0) {
    t.deps = { ...base }; // each run counts afresh
    const n = countSubrequests(t);
    await runCron(t.deps);
    runs++;
    assert.ok(n.d1 + n.apns <= 44 + 2, `run ${runs}: ${n.d1} + ${n.apns}`);
    t.clock.now += 60;
    assert.ok(runs < 10);
  }
  assert.ok(runs >= 3, `${runs} runs: the budget was binding`);
});

// ---- #546: a card without waiting for a session edge -------------------------

const startBody = (device_id, c) => ({ device_id, kind: "la_start", token: tok(c), env: "production" });
const sent = (t) => t.takeCalls().map((c) => [c.token, c.headers["apns-push-type"] === "alert" ? "alert" : c.body.aps.event]);
const MAC2 = "2".repeat(64);

test("#546: a new la_start token while the Mac is active starts a card at once, exactly once", async () => {
  const t = setup();
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working"), S("b", "idle")]));
  await t.settle();
  t.clock.now += 5; // 5 s after the edge's started_at: the token, not START_GAP_S, guards this start
  await registerPhone(t); // alert tok1, la_start tok2
  await t.settle();
  const calls = t.takeCalls();
  assert.deepEqual(calls.map((c) => [c.token, c.body.aps.event]), [[tok("2"), "start"]]);
  assert.equal(calls[0].headers["apns-push-type"], "liveactivity");
  assert.equal(calls[0].headers["apns-priority"], "5");
  assert.equal(calls[0].body.aps.timestamp, t.clock.now);
  assert.deepEqual(calls[0].body.aps.attributes, { mac_id: MAC, mac_name: "Studio" });
  assert.deepEqual(calls[0].body.aps["content-state"].counts, { blocked: 0, working: 1, idle: 1, done: 0 });
  // Two posts of one new token before either start runs: one start.
  await putToken(t.deps, ALICE, startBody(PHONE2, "6"));
  await putToken(t.deps, ALICE, startBody(PHONE2, "6"));
  await t.settle();
  assert.deepEqual(sent(t), [[tok("6"), "start"]]);
  // A new alert token is not a start token.
  await putToken(t.deps, ALICE, alertBody(PHONE, "7"));
  await t.settle();
  assert.deepEqual(sent(t), []);
});

test("#546: the same la_start token re-posted while active with no card starts nothing (every app launch)", async () => {
  const t = setup();
  await registerPhone(t);
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await putToken(t.deps, ALICE, cardBody(PHONE, MAC));
  await t.settle();
  assert.deepEqual(sent(t), [[tok("2"), "start"], [tok("3"), "update"]], "edge start, then the card's catch-up");
  // The user dismisses the card: iOS deletes its update token.
  await deleteTokens(t.deps, ALICE, { device_id: PHONE, kind: "la_update", activity_id: cardBody(PHONE, MAC).activity_id });
  t.clock.now += 3600;
  const second = "c1".repeat(32);
  t.raw.prepare(`INSERT INTO sessions VALUES (?, ?, 0, 0, NULL)`).run(second, ALICE);
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 2 }); // heartbeat: still working
  await registerPhone(t); // the app launches: the same alert and la_start tokens again
  await putToken(t.deps, ALICE, startBody(PHONE, "2"), second);
  await t.settle();
  assert.deepEqual(sent(t), [], "a dismissal sticks");
  assert.deepEqual(t.rows(`SELECT token, updated_at, token_hash FROM push_tokens WHERE kind = 'la_start'`), [
    { token: tok("2"), updated_at: t.clock.now, token_hash: second },
  ], "the re-post still refreshes the row");
  await putToken(t.deps, ALICE, startBody(PHONE, "4")); // the token rotates (app update)
  await t.settle();
  assert.deepEqual(sent(t), [[tok("4"), "start"]]);
});

test("#546: a new la_start token starts nothing for an idle, offline, lapsed or silent Mac", async () => {
  const cases = {
    silent: async () => {},
    idle: async (t) => postSessions(t.deps, ALICE, sessions(1, [S("a", "idle"), S("b", "done")])),
    offline: async (t) => {
      await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
      await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 2, offline: true });
    },
    lapsed: async (t) => {
      await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
      t.clock.now += 180; // no heartbeat for 180 s; the cron has not marked it offline yet
    },
    "179 s": async (t) => {
      await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
      t.clock.now += 179;
    },
  };
  for (const [name, arrange] of Object.entries(cases)) {
    const t = setup();
    await arrange(t);
    await t.settle();
    t.takeCalls();
    await registerPhone(t);
    await t.settle();
    assert.deepEqual(sent(t), name === "179 s" ? [[tok("2"), "start"]] : [], name);
  }
});

test("#546: a new la_start token skips a Mac the phone already shows a card for", async () => {
  const t = setup();
  t.raw.prepare(`INSERT INTO devices VALUES (?, ?, ?, 0, 0)`).run(ALICE, MAC2, "Other");
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await postSessions(t.deps, ALICE, { mac_id: MAC2, seq: 1, sessions: [S("x", "blocked")] });
  await putToken(t.deps, ALICE, cardBody(PHONE, MAC));
  await t.settle();
  t.takeCalls();
  await putToken(t.deps, ALICE, startBody(PHONE, "5"));
  await t.settle();
  const calls = t.takeCalls();
  assert.deepEqual(calls.map((c) => [c.token, c.body.aps.event, c.body.aps.attributes.mac_id]), [[tok("5"), "start", MAC2]]);
  assert.equal(calls[0].body.aps.attributes.mac_name, "Other");
});

// A phone with a card on MAC, the Mac working; then 120 s on (past START_GAP_S) with a heartbeat.
async function cardOn(t) {
  await registerPhone(t);
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await putToken(t.deps, ALICE, cardBody(PHONE, MAC));
  await t.settle();
  t.clock.now += 120;
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 2 });
  t.takeCalls();
}
const ROTATE_AGE = LA_MAX_AGE_S - ROTATE_LEAD_S; // 7 h 50 min
const expire = (t, age = ROTATE_AGE) => t.raw.prepare(`UPDATE push_tokens SET created_at = ? WHERE kind = 'la_update'`).run(t.clock.now - age);
const kinds = (t) => t.rows(`SELECT kind FROM push_tokens ORDER BY kind`).map((r) => r.kind);

test("#546: 10 min before iOS's 8 h limit, an active Mac's card is ended and the phone push-started again, once", async () => {
  const t = setup();
  await cardOn(t);
  expire(t, ROTATE_AGE - 1);
  await runCron(t.deps);
  assert.deepEqual(sent(t), [], "younger than 7 h 50 min: untouched");
  assert.deepEqual(kinds(t), ["alert", "la_start", "la_update"]);
  expire(t);
  await runCron(t.deps);
  const calls = t.takeCalls();
  assert.deepEqual(calls.map((c) => [c.token, c.body.aps.event]), [[tok("3"), "end"], [tok("2"), "start"]], "old card ends, la_start starts");
  const [end, start] = calls;
  assert.equal(end.body.aps["dismissal-date"], t.clock.now, "gone at once, never beside the new card");
  assert.equal(end.headers["apns-priority"], "5");
  assert.equal(end.body.aps["content-state"].online, true);
  assert.equal(end.body.aps["content-state"].counts.working, 1);
  assert.deepEqual(start.body.aps.attributes, { mac_id: MAC, mac_name: "Studio" });
  assert.equal(start.body.aps["content-state"].counts.working, 1);
  assert.deepEqual(kinds(t), ["alert", "la_start"], "the old card is gone");
  await runCron(t.deps);
  assert.deepEqual(sent(t), [], "once");
  await putToken(t.deps, ALICE, cardBody(PHONE, MAC, "4")); // the new card registers
  await t.settle();
  assert.deepEqual(sent(t), [[tok("4"), "update"]]);
});

test("#546: the rotation only ends the card of an idle or lapsing Mac; the next edge still starts", async () => {
  for (const name of ["idle", "lapsing"]) {
    const t = setup();
    await cardOn(t);
    if (name === "idle") await postSessions(t.deps, ALICE, sessions(3, [S("a", "idle")]));
    else t.clock.now += 180;
    await t.settle();
    t.takeCalls();
    expire(t);
    await runCron(t.deps);
    const calls = t.takeCalls();
    assert.deepEqual(calls.map((c) => [c.token, c.body.aps.event]), [[tok("3"), "end"]], `${name}: the old card ends, no start`);
    assert.equal(calls[0].body.aps["dismissal-date"], t.clock.now);
    assert.deepEqual(kinds(t), ["alert", "la_start"], `${name}: nothing pending`);
    t.clock.now += 60;
    await postSessions(t.deps, ALICE, sessions(4, [S("a", "working")]));
    await t.settle();
    assert.deepEqual(sent(t), [[tok("2"), "start"]], name);
  }
});

test("#546: an expired card waits out START_GAP_S, then ends and restarts, or only ends if a newer card landed", async () => {
  for (const landed of [false, true]) {
    const t = setup();
    await cardOn(t);
    expire(t);
    // A session enters blocked just before the cron: started_at = now (this phone still had its card).
    await postSessions(t.deps, ALICE, sessions(3, [S("a", "blocked")]));
    await t.settle();
    t.takeCalls();
    await runCron(t.deps);
    assert.deepEqual(sent(t), [], "inside the gap: wait");
    assert.deepEqual(kinds(t), ["alert", "la_expired", "la_start"], "kept pending");
    if (landed) await putToken(t.deps, ALICE, { ...cardBody(PHONE, MAC, "5"), activity_id: "act-new" });
    await t.settle();
    t.takeCalls();
    t.clock.now += 60;
    await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 4 });
    await runCron(t.deps);
    const calls = t.takeCalls();
    assert.deepEqual(calls.map((c) => [c.token, c.body.aps.event]), landed ? [[tok("3"), "end"]] : [[tok("3"), "end"], [tok("2"), "start"]], `landed: ${landed}`);
    assert.equal(calls[0].body.aps["dismissal-date"], t.clock.now);
    assert.deepEqual(kinds(t), landed ? ["alert", "la_start", "la_update"] : ["alert", "la_start"]);
  }
});

test("#546: an expired card with no la_start token, a dead one, or no Mac only ends and is cleared", async () => {
  const t = setup();
  await cardOn(t);
  await deleteTokens(t.deps, ALICE, { device_id: PHONE, kind: "la_start" });
  expire(t);
  await runCron(t.deps);
  assert.deepEqual(sent(t), [[tok("3"), "end"]]);
  assert.deepEqual(kinds(t), ["alert"]);

  const u = setup();
  await cardOn(u);
  u.answers.set(tok("2"), { status: 410, reason: "Unregistered" });
  u.answers.set(tok("3"), { status: 410, reason: "Unregistered" }); // iOS may already have dropped it
  expire(u);
  await runCron(u.deps);
  assert.deepEqual(sent(u), [[tok("3"), "end"], [tok("2"), "start"]]);
  assert.deepEqual(kinds(u), ["alert"], "the dead la_start and the expired card both go");

  const v = setup();
  await cardOn(v);
  v.raw.prepare(`DELETE FROM push_macs`).run(); // the Mac's status row is gone
  expire(v);
  await runCron(v.deps);
  const [end, ...rest] = v.takeCalls();
  assert.deepEqual([end.token, end.body.aps.event, rest.length], [tok("3"), "end", 0]);
  assert.deepEqual(end.body.aps["content-state"], { v: 1, online: false, counts: { blocked: 0, working: 0, idle: 0, done: 0 }, sessions: [], more: 0 });
  assert.deepEqual(kinds(v), ["alert", "la_start"]);
});

test("#546: cron restarts stay within the budget after the lapses; the rest restart next minute, none lost", async () => {
  const t = setup();
  t.raw.prepare(`INSERT INTO devices VALUES (?, ?, ?, 0, 0)`).run(ALICE, MAC2, "Other");
  const hex = (i, p) => `${p}${i.toString(16)}`.repeat(32);
  const ids = Array.from({ length: 10 }, (_, i) => i + 1);
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await postSessions(t.deps, ALICE, { mac_id: MAC2, seq: 1, sessions: [S("x", "working")] });
  for (const i of ids) {
    await putToken(t.deps, ALICE, { device_id: phoneId(i), kind: "la_start", token: hex(i, "a"), env: "production" });
    assert.equal((await putToken(t.deps, ALICE, { ...cardBody(phoneId(i), MAC), token: hex(i, "c") })).status, 204);
    if (i <= 3) assert.equal((await putToken(t.deps, ALICE, { ...cardBody(phoneId(i), MAC2), token: hex(i, "d") })).status, 204);
  }
  await t.settle();
  t.clock.now += 200; // MAC2 is silent: it lapses; MAC heartbeats
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 2 });
  t.takeCalls();
  expire(t);
  t.raw.prepare(`UPDATE push_tokens SET created_at = ? WHERE mac_id = ?`).run(t.clock.now, MAC2); // MAC2's cards are fresh
  const base = t.deps;
  const run = async () => {
    t.deps = { ...base, budget: 13 };
    const n = countSubrequests(t);
    await runCron(t.deps);
    assert.ok(n.d1 + n.apns <= 13 + 2, `${n.d1} + ${n.apns}`);
    return t.takeCalls().map((c) => [c.token.slice(0, 2), c.body.aps.event]);
  };
  // Lapse: 3 ends + 3 queries = 6; restarts: end + start + 1 (batch), then 2 each: 3 fit in 13.
  const first = await run();
  assert.deepEqual(first.filter(([k]) => k[0] === "d").map(([k, e]) => `${k}:${e}`).sort(), ["d1:end", "d2:end", "d3:end"], "the lapse first");
  const started = first.filter(([, e]) => e === "start").map(([k]) => k);
  const ended = first.filter(([k]) => k[0] === "c").map(([k, e]) => (assert.equal(e, "end"), k));
  assert.equal(started.length, 3);
  assert.deepEqual(ended.map((k) => k[1]).sort(), started.map((k) => k[1]).sort(), "each start with its old card's end");
  assert.equal(t.rows(`SELECT * FROM push_tokens WHERE kind = 'la_expired'`).length, 7, "the rest wait");
  // Then 1 + 2 + 2 + ... : 6 fit in 13, then the last one.
  for (const want of [6, 1]) {
    t.clock.now += 60;
    await postSessions(t.deps, ALICE, { mac_id: MAC, seq: t.clock.now });
    const next = await run();
    assert.equal(next.length, 2 * want);
    for (const [k, e] of next) (k[0] === "a" ? started : ended).push(k), assert.equal(e, k[0] === "a" ? "start" : "end");
  }
  assert.deepEqual(started.sort(), ids.map((i) => hex(i, "a").slice(0, 2)).sort(), "every phone once");
  assert.deepEqual(ended.sort(), ids.map((i) => hex(i, "c").slice(0, 2)).sort(), "every old card once");
  assert.deepEqual(await run(), []);
  assert.equal(t.rows(`SELECT * FROM push_tokens WHERE kind = 'la_expired'`).length, 0);
});

// ---- #546 round 3 (QA #399) --------------------------------------------------

// cardOn, then rotated while an edge start is under 60 s old: the la_expired row waits.
async function waiting(t) {
  await cardOn(t);
  expire(t);
  await postSessions(t.deps, ALICE, sessions(3, [S("a", "blocked")]));
  await t.settle();
  await runCron(t.deps);
  t.takeCalls();
  assert.deepEqual(kinds(t), ["alert", "la_expired", "la_start"], "waiting");
}
const startedAt = (t) => t.rows(`SELECT started_at FROM push_macs WHERE mac_id = ?`, MAC)[0].started_at;

test("#546 W3: an la_update re-post of the SAME activity while its rotation waits is no card: it still restarts", async () => {
  const t = setup();
  await waiting(t);
  await putToken(t.deps, ALICE, cardBody(PHONE, MAC)); // iOS re-posts the ended activity's cached token
  await t.settle();
  t.takeCalls();
  t.clock.now += 60;
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 4 });
  await runCron(t.deps);
  assert.deepEqual(sent(t), [[tok("3"), "end"], [tok("2"), "start"]]);
});

test("#546 W1: a token-start sets started_at; an edge 5 s later sends no second start", async () => {
  const t = setup();
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  t.clock.now += 120; // the first edge's started_at is long past
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 2 });
  await registerPhone(t);
  await t.settle();
  assert.deepEqual(sent(t), [[tok("2"), "start"]]);
  assert.equal(startedAt(t), t.clock.now);
  t.clock.now += 5;
  await postSessions(t.deps, ALICE, sessions(3, [S("a", "blocked")]));
  await t.settle();
  assert.deepEqual(sent(t), [[tok("1"), "alert"]], "the card's update token has not landed: no second start");
});

test("#546 W1: a token-start landing between a post's load and its upsert still holds that post's start back", async () => {
  const t = setup();
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  t.clock.now += 120;
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 2 });
  await putToken(t.deps, ALICE, alertBody(PHONE));
  await t.settle();
  t.takeCalls();
  interpose(t, "INSERT INTO push_macs", async () => {
    await putToken(t.deps, ALICE, startBody(PHONE, "2"));
    await t.settle();
  });
  await postSessions(t.deps, ALICE, sessions(3, [S("a", "blocked")]));
  await t.settle();
  assert.deepEqual(sent(t).sort(), [[tok("1"), "alert"], [tok("2"), "start"]], "one start, the token's");
});

test("#546 W2: a restart sets started_at; an edge 5 s later sends no second start", async () => {
  const t = setup();
  await cardOn(t);
  expire(t);
  await runCron(t.deps);
  assert.deepEqual(sent(t), [[tok("3"), "end"], [tok("2"), "start"]]);
  assert.equal(startedAt(t), t.clock.now);
  t.clock.now += 5;
  await postSessions(t.deps, ALICE, sessions(3, [S("a", "blocked")]));
  await t.settle();
  assert.deepEqual(sent(t), [[tok("1"), "alert"]]);
});

test("#546 W6: a new la_start token during a wait starts once; the cron waits again, then only ends the old card", async () => {
  const t = setup();
  await waiting(t); // edge at E, cron at E: wait
  t.clock.now += 55;
  await putToken(t.deps, ALICE, startBody(PHONE, "4"));
  await t.settle();
  assert.deepEqual(sent(t), [[tok("4"), "start"]]);
  t.clock.now += 5; // E + 60: the edge's gap is over, the token-start's is not
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 4 });
  await runCron(t.deps);
  assert.deepEqual(sent(t), [], "no second start");
  assert.deepEqual(kinds(t), ["alert", "la_expired", "la_start"]);
  await putToken(t.deps, ALICE, { ...cardBody(PHONE, MAC, "5"), activity_id: "act-new" });
  await t.settle();
  t.takeCalls();
  t.clock.now += 60;
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 5 });
  await runCron(t.deps);
  assert.deepEqual(sent(t), [[tok("3"), "end"]]);
});

test("#546 W5: a DELETE of the activity while its rotation waits takes the la_expired row: no restart", async () => {
  const t = setup();
  await waiting(t);
  await deleteTokens(t.deps, ALICE, { device_id: PHONE, kind: "la_update", activity_id: cardBody(PHONE, MAC).activity_id });
  assert.deepEqual(kinds(t), ["alert", "la_start"]);
  t.clock.now += 60;
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 4 });
  await runCron(t.deps);
  assert.deepEqual(sent(t), []);
});

test("#546 M10c: deleteDevice while a rotation waits: the next cron ends that card and drops it", async () => {
  const t = setup();
  await waiting(t);
  await t.deps.db.batch([
    t.deps.db.prepare(`DELETE FROM devices WHERE email = ?1 AND device_id = ?2`).bind(ALICE, MAC),
    ...purgeMacStatements(t.deps.db, ALICE, MAC),
  ]);
  assert.deepEqual(kinds(t), ["alert", "la_expired", "la_start"], "the purge leaves the la_expired row");
  await runCron(t.deps);
  const calls = t.takeCalls();
  assert.deepEqual(calls.map((c) => [c.token, c.body.aps.event]), [[tok("3"), "end"]], "no start for a deleted Mac");
  assert.equal(calls[0].body.aps["dismissal-date"], t.clock.now);
  assert.deepEqual(calls[0].body.aps["content-state"].online, false);
  assert.deepEqual(kinds(t), ["alert", "la_start"]);
  await runCron(t.deps);
  assert.deepEqual(sent(t), [], "once");
});

test("#546 M10b: a phone evicted past MAX_PHONES while its rotation waits goes with its la_expired row", async () => {
  const t = setup();
  await waiting(t);
  for (let i = 1; i <= 10; i++) {
    t.clock.now += 1;
    await putToken(t.deps, ALICE, alertBody(phoneId(i)));
  }
  assert.ok(!phones(t).includes(PHONE), "least recently updated: evicted");
  assert.deepEqual(t.rows(`SELECT kind FROM push_tokens WHERE device_id = ?`, PHONE), []);
  t.clock.now += 60;
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 4 });
  await runCron(t.deps);
  assert.deepEqual(sent(t), []);
});

// ---- #548 (QA #401) -----------------------------------------------------------

test("#548 N5: a DELETE of one activity leaves another activity's la_expired row", async () => {
  const t = setup();
  t.raw.prepare(`INSERT INTO devices VALUES (?, ?, ?, 0, 0)`).run(ALICE, MAC2, "Other");
  await registerPhone(t);
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await postSessions(t.deps, ALICE, { mac_id: MAC2, seq: 1, sessions: [S("x", "working")] });
  await putToken(t.deps, ALICE, cardBody(PHONE, MAC));
  await putToken(t.deps, ALICE, cardBody(PHONE, MAC2, "5"));
  await t.settle();
  t.clock.now += 120;
  expire(t);
  await postSessions(t.deps, ALICE, sessions(2, [S("a", "blocked")])); // both rotations wait out the gap
  await postSessions(t.deps, ALICE, { mac_id: MAC2, seq: 2, sessions: [S("x", "blocked")] });
  await t.settle();
  await runCron(t.deps);
  t.takeCalls();
  await deleteTokens(t.deps, ALICE, { device_id: PHONE, kind: "la_update", activity_id: cardBody(PHONE, MAC).activity_id });
  assert.deepEqual(t.rows(`SELECT activity_id FROM push_tokens WHERE kind = 'la_expired'`), [{ activity_id: cardBody(PHONE, MAC2).activity_id }]);
  t.clock.now += 60;
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 3 });
  await postSessions(t.deps, ALICE, { mac_id: MAC2, seq: 3 });
  await runCron(t.deps);
  assert.deepEqual(sent(t), [[tok("5"), "end"], [tok("2"), "start"]], "only the other Mac's card rotates");
});

test("#548 C2: a token-start bumps started_at only when APNs answered ok; a Mac that wants no card never", async () => {
  const t = setup();
  t.raw.prepare(`INSERT INTO devices VALUES (?, ?, ?, 0, 0)`).run(ALICE, MAC2, "Other");
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await postSessions(t.deps, ALICE, { mac_id: MAC2, seq: 1, sessions: [S("x", "idle")] });
  await t.settle();
  t.clock.now += 120;
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 2 });
  const at = () => t.rows(`SELECT mac_id, started_at, rev FROM push_macs ORDER BY mac_id`);
  const before = at();
  t.answers.set(tok("4"), { status: 410, reason: "Unregistered" });
  t.answers.set(tok("5"), { status: 500, reason: "InternalServerError" });
  for (const c of ["4", "5"]) {
    const base = t.deps;
    const n = countSubrequests(t);
    await putToken(t.deps, ALICE, startBody(PHONE, c));
    await t.settle();
    t.deps = base;
    assert.deepEqual(sent(t), [[tok(c), "start"]]);
    assert.deepEqual(at(), before, `${c}: no card, no bump`);
    // upsert batch, Mac SELECT, the send; then the drop batch for the 410 only.
    assert.deepEqual(n, { d1: c === "4" ? 3 : 2, apns: 1 }, c);
  }
  await putToken(t.deps, ALICE, startBody(PHONE, "6"));
  await t.settle();
  assert.deepEqual(sent(t), [[tok("6"), "start"]]);
  const after = at();
  assert.equal(after[1].mac_id, MAC);
  assert.deepEqual(after[1], { ...before[1], started_at: t.clock.now, rev: before[1].rev + 1 }, "ok: bumped");
  assert.deepEqual(after[0], before[0], "the idle Mac got no start and no bump");
});

test("#548 C2: a restart bumps started_at only when its start answered ok", async () => {
  for (const status of [410, 500]) {
    const t = setup();
    await cardOn(t);
    const before = startedAt(t);
    t.answers.set(tok("2"), { status, reason: "x" });
    expire(t);
    await runCron(t.deps);
    assert.deepEqual(sent(t), [[tok("3"), "end"], [tok("2"), "start"]]);
    assert.equal(startedAt(t), before, `${status}`);
  }
});

test("#548 C4: a card being rotated out re-posted with a new token: the token goes to its la_expired row, which the restart ends", async () => {
  const t = setup();
  await waiting(t);
  await putToken(t.deps, ALICE, { ...cardBody(PHONE, MAC, "9"), env: "sandbox" }); // ActivityKit rotated the old card's token
  await t.settle();
  assert.deepEqual(sent(t), [], "no catch-up for a card on its way out");
  assert.deepEqual(t.rows(`SELECT kind, token, env FROM push_tokens WHERE kind LIKE 'la_%' ORDER BY kind`), [
    { kind: "la_expired", token: tok("9"), env: "sandbox" },
    { kind: "la_start", token: tok("2"), env: "production" },
  ], "no la_update row: no new 7 h 50 min clock");
  t.clock.now += 60;
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 4 });
  await runCron(t.deps);
  const calls = t.takeCalls();
  assert.deepEqual(calls.map((c) => [c.token, c.body.aps.event]), [[tok("9"), "end"], [tok("2"), "start"]]);
  assert.ok(calls[0].url.includes("api.sandbox.push.apple.com"), "the end goes to the new token's env");
  assert.deepEqual(kinds(t), ["alert", "la_start"]);
  await putToken(t.deps, ALICE, { ...cardBody(PHONE, MAC, "5"), activity_id: "act-new" }); // the new card registers
  await t.settle();
  assert.deepEqual(sent(t), [[tok("5"), "update"]]);
  // Once its la_expired row is gone, a re-post of the old activity is a card again (as before #548).
  // It deletes act-new: the W10 residual, closed on the iOS side by prosper-ios 199d5fc.
  await putToken(t.deps, ALICE, cardBody(PHONE, MAC, "9"));
  await t.settle();
  assert.deepEqual(sent(t), [[tok("9"), "update"]]);
  assert.deepEqual(t.rows(`SELECT activity_id FROM push_tokens WHERE kind = 'la_update'`), [{ activity_id: cardBody(PHONE, MAC).activity_id }]);
});

test("#548 C4: a live card re-posted with the same token still gets its catch-up (every app launch)", async () => {
  const t = setup();
  await cardOn(t);
  await putToken(t.deps, ALICE, cardBody(PHONE, MAC)); // no la_expired row: not rotating
  await t.settle();
  assert.deepEqual(sent(t), [[tok("3"), "update"]]);
  assert.deepEqual(kinds(t), ["alert", "la_start", "la_update"]);
});

test("#548 C4: a re-post of a card being rotated out leaves the newer card that already landed", async () => {
  const t = setup();
  await waiting(t);
  await putToken(t.deps, ALICE, { ...cardBody(PHONE, MAC, "5"), activity_id: "act-new" });
  await putToken(t.deps, ALICE, cardBody(PHONE, MAC, "9"));
  await t.settle();
  assert.deepEqual(sent(t), [[tok("5"), "update"]]);
  assert.deepEqual(t.rows(`SELECT activity_id, token FROM push_tokens WHERE kind = 'la_update'`), [{ activity_id: "act-new", token: tok("5") }]);
  t.clock.now += 60;
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 4 });
  await runCron(t.deps);
  assert.deepEqual(sent(t), [[tok("9"), "end"]], "the old card ends at its new token; the new card stays");
  assert.deepEqual(kinds(t), ["alert", "la_start", "la_update"]);
});

// ---- #573 (QA #399 v9 item 4): end a card before a request path wipes its row ----

const H2 = "a2".repeat(32); // Alice's second session, the one PHONE2 registered under
// [email, device, kind, activity, mac, token char, token_hash]
const CARDS = [
  [ALICE, PHONE, "alert", "", null, "1", HASH[ALICE]],
  [ALICE, PHONE, "la_start", "", null, "2", HASH[ALICE]],
  [ALICE, PHONE, "la_update", "act-A", MAC, "3", HASH[ALICE]],
  [ALICE, PHONE, "la_expired", "act-B", MAC2, "4", HASH[ALICE]],
  [ALICE, PHONE2, "la_update", "act-D", MAC, "6", H2],
  [ALICE, PHONE2, "la_update", "act-F", MAC2, "7", H2],
  [ALICE, PHONE2, "la_expired", "act-G", MAC, "8", H2],
  [BOB, PHONE, "la_update", "act-E", BOB_MAC, "9", HASH[BOB]],
  [BOB, PHONE, "la_update", "act-H", MAC, "5", HASH[BOB]], // QA #431 I2: Bob's card on Alice's mac id
];
function insertCard(t, [email, device, kind, activity, mac, token, hash]) {
  t.raw
    .prepare(`INSERT INTO push_tokens (email, device_id, kind, activity_id, mac_id, token, env, created_at, updated_at, token_hash)
      VALUES (?, ?, ?, ?, ?, ?, 'production', ?, ?, ?)`)
    .run(email, device, kind, activity, mac, token.length === 1 ? tok(token) : token, t.clock.now, t.clock.now, hash);
}
function withCards() {
  const t = setup();
  for (const c of CARDS) insertCard(t, c);
  return t;
}
const ended = (t) => {
  const calls = t.takeCalls();
  for (const c of calls) {
    assert.equal(c.body.aps.event, "end", c.token);
    assert.equal(c.body.aps["dismissal-date"], t.clock.now);
    assert.equal(c.body.aps["content-state"].online, false);
    assert.equal(c.headers["apns-priority"], "5");
  }
  return calls.map((c) => c.token[0]).sort().join("");
};
const left = (t) => t.rows(`SELECT token FROM push_tokens`).map((r) => r.token[0]).sort().join("");

test("#573: a kind-less DELETE ends each la_update and la_expired card of that phone, only that phone, then deletes", async () => {
  const t = withCards();
  const n = countSubrequests(t);
  assert.equal((await deleteTokens(t.deps, ALICE, { device_id: PHONE, activity_id: "act-A" })).status, 204);
  assert.equal(ended(t), "3", "an activity-scoped DELETE ends that card only");
  assert.equal(left(t), "12456789");
  assert.deepEqual(n, { d1: 2, apns: 1 }, "the card SELECT, the end, one batch");
  insertCard(t, CARDS[2]);
  n.d1 = n.apns = 0;
  assert.equal((await deleteTokens(t.deps, ALICE, { device_id: PHONE })).status, 204);
  assert.equal(ended(t), "34", "PHONE's la_update and la_expired; not PHONE2's, not Bob's PHONE");
  assert.equal(left(t), "56789");
  assert.deepEqual(n, { d1: 2, apns: 2 });
  await deleteTokens(t.deps, ALICE, { device_id: PHONE });
  assert.equal(ended(t), "", "nothing left to end");
});

test("#573: a kind la_update DELETE (a dismissal the phone ended) and an alert/la_start DELETE send no end", async () => {
  const t = withCards();
  const n = countSubrequests(t);
  await deleteTokens(t.deps, ALICE, { device_id: PHONE, kind: "la_update", activity_id: "act-A" });
  await deleteTokens(t.deps, ALICE, { device_id: PHONE, kind: "la_update" });
  await deleteTokens(t.deps, ALICE, { device_id: PHONE, kind: "la_start" });
  await deleteTokens(t.deps, ALICE, { device_id: PHONE, kind: "alert" });
  assert.equal(ended(t), "");
  assert.equal(left(t), "56789");
  assert.deepEqual(n, { d1: 4, apns: 0 }, "one DELETE each, as before");
});

test("#573: a dead (410) or failing (500) end still deletes the row", async () => {
  const t = withCards();
  t.answers.set(tok("3"), { status: 410, reason: "Unregistered" });
  t.answers.set(tok("4"), { status: 500, reason: "InternalServerError" });
  const n = countSubrequests(t);
  await deleteTokens(t.deps, ALICE, { device_id: PHONE });
  assert.equal(ended(t), "34");
  assert.equal(left(t), "56789");
  assert.deepEqual(n, { d1: 2, apns: 2 }, "the dead row rides the DELETE's batch");
  // A purge path: the dead row and the purge share the one batch.
  t.answers.set(tok("6"), { status: 410, reason: "Unregistered" });
  t.answers.set(tok("7"), { status: 500, reason: "InternalServerError" });
  n.d1 = n.apns = 0;
  await purgeAccount(t.deps, ALICE);
  assert.equal(ended(t), "678");
  assert.equal(left(t), "59");
  assert.deepEqual(n, { d1: 2, apns: 3 });
});

test("#573 / QA #431 L1: an end APNs never answers still lets a kind-less DELETE delete its rows", { timeout: 2000 }, async () => {
  const t = withCards();
  t.answers.set(tok("3"), { hang: true });
  assert.equal((await deleteTokens(t.deps, ALICE, { device_id: PHONE })).status, 204);
  assert.equal(ended(t), "34");
  assert.equal(left(t), "56789");
});

// What the route passes as extra: its own statements, run in the purge's batch.
const extraRow = (t) => [t.deps.db.prepare(`DELETE FROM devices WHERE email = ?1`).bind(ALICE)];
const ROUTES = [
  ["deleteDevice", (t, ex) => purgeMac(t.deps, ALICE, MAC, ex)],
  ["deleteAccount", (t, ex) => purgeAccount(t.deps, ALICE, ex)],
  ["logout", (t) => logout(t.deps, H2)],
];

test("#573: deleteDevice, deleteAccount and logout end exactly the cards they purge, then purge in one batch", async () => {
  const want = { deleteDevice: ["36", "12478"], deleteAccount: ["34678", ""], logout: ["678", "1234"] };
  for (const [name, run] of ROUTES) {
    const t = withCards();
    const order = [];
    const { send, db } = t.deps;
    t.deps.send = (p) => (order.push(`end ${p.row.token[0]}`), send(p));
    t.deps.db = { ...db, batch: (stmts) => (order.push("batch"), db.batch(stmts)) };
    const n = countSubrequests(t);
    await run(t, extraRow(t));
    const [ends, rest] = want[name];
    assert.equal(ended(t), ends, name);
    assert.equal(left(t), [...rest, "5", "9"].sort().join(""), `${name}: Bob's cards stay, the one on MAC too`);
    assert.deepEqual([...order.slice(0, -1).sort(), order.at(-1)], [...[...ends].map((c) => `end ${c}`), "batch"], `${name}: every end before the purge`);
    // #2775: logout also reads the channel Macs its Bearer enrolled (their pending sends get receipts).
    assert.deepEqual(n, { d1: name === "logout" ? 3 : 2, apns: ends.length }, `${name}: the card SELECT, the ends, one batch`);
    const devices = t.rows(`SELECT device_id FROM devices WHERE email = ?`, ALICE).length;
    assert.equal(devices, name === "logout" ? 1 : 0, `${name}: the route's extra statements ran`);
    if (name === "logout") assert.deepEqual(t.rows(`SELECT email FROM sessions WHERE token_hash = ?`, H2), []);
  }
});

test("#573: past END_MAX cards every route stays under 50 subrequests and still deletes every row", async () => {
  const WAKE_SWEEP = 2 + 2 * 5; // deleteAccount's KV sweep: 2 lists + wake/wakemeta for a tested K = 5 devTags (client-chosen, not bounded by DEVICE_LIMIT)
  const many = (device, i, kind = i % 2 ? "la_expired" : "la_update") =>
    [ALICE, device, kind, `act-${i}`, MAC, String(i).padStart(2, "0").repeat(32), HASH[ALICE]];
  const paths = [
    ["DELETE", (t) => deleteTokens(t.deps, ALICE, { device_id: PHONE }), (i) => many(PHONE, i), SESSION_CHECK],
    ["deleteDevice", (t) => purgeMac(t.deps, ALICE, MAC, extraRow(t)), (i) => many(phoneId(i), i, "la_update"), SESSION_CHECK],
    ["deleteAccount", (t) => purgeAccount(t.deps, ALICE, extraRow(t)), (i) => many(phoneId(i % 10), i), SESSION_CHECK + WAKE_SWEEP],
    ["logout", (t) => logout(t.deps, HASH[ALICE]), (i) => many(phoneId(i % 10), i), 0], // reads the bearer itself
  ];
  for (const [name, run, row, around] of paths) {
    const t = setup();
    for (let i = 0; i < END_MAX + 10; i++) insertCard(t, row(i));
    t.answers.set("00".repeat(32), { status: 410, reason: "Unregistered" }); // rides the one batch
    const n = countSubrequests(t);
    await run(t);
    assert.equal(t.takeCalls().length, END_MAX, name);
    assert.deepEqual(n, { d1: name === "logout" ? 3 : 2, apns: END_MAX }, `${name}: SELECT, ends, one batch`); // #2775: logout reads its channel Macs
    assert.ok(n.d1 + n.apns + around <= 50, `${name}: ${n.d1} + ${n.apns} + ${around}`);
    assert.equal(t.rows(`SELECT * FROM push_tokens WHERE email = ? AND kind LIKE 'la_%'`, ALICE).length, 0, `${name}: every row goes`);
  }
});

// ---- #770: Battery saver mode per token; QA #600 INFO-2 retries -------------

const saverCard = (device, c, mode = "saver", mac_id = MAC) => ({ ...cardBody(device, mac_id, c), mode });
const due = (t) => t.rows(`SELECT token, mode, pushed_at, due_at, fails FROM push_tokens WHERE kind = 'la_update' ORDER BY token`);
const updates = (t) => t.takeCalls().map((c) => [c.token, c.body.aps.event, c.headers["apns-priority"]]);
const beatAt = (t, seq) => postSessions(t.deps, ALICE, { mac_id: MAC, seq });

test("#770 tokens: the mode is stored per token; a re-post sets it; missing or junk is live; old rows read live", async () => {
  const t = setup();
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await putToken(t.deps, ALICE, { ...alertBody(PHONE, "1"), mode: "saver" });
  await putToken(t.deps, ALICE, { ...startBody(PHONE, "2"), mode: "saver" });
  await putToken(t.deps, ALICE, saverCard(PHONE, "3"));
  await putToken(t.deps, ALICE, alertBody(PHONE2, "5")); // an old phone: no mode
  const modes = () => t.rows(`SELECT device_id, kind, mode FROM push_tokens ORDER BY device_id, kind`).map((r) => `${r.device_id.slice(0, 2)} ${r.kind} ${r.mode}`);
  assert.deepEqual(modes(), ["3F alert saver", "3F la_start saver", "3F la_update saver", "9C alert live"]);
  await putToken(t.deps, ALICE, saverCard(PHONE, "3", "live")); // same token, Settings > Updates flipped
  await putToken(t.deps, ALICE, { ...alertBody(PHONE, "1"), mode: "SAVER" });
  await putToken(t.deps, ALICE, { ...alertBody(PHONE2, "5"), mode: "saver" });
  assert.deepEqual(modes(), ["3F alert live", "3F la_start saver", "3F la_update live", "9C alert saver"]);
  await putToken(t.deps, ALICE, saverCard(PHONE, "4")); // a new token value for the card
  assert.deepEqual(t.rows(`SELECT token, mode FROM push_tokens WHERE kind = 'la_update'`), [{ token: tok("4"), mode: "saver" }]);
  insertCard(t, [BOB, PHONE, "la_update", "act-old", BOB_MAC, "9", HASH[BOB]]); // the Worker before #770 inserting
  assert.deepEqual(t.rows(`SELECT mode, pushed_at, due_at, fails FROM push_tokens WHERE email = ?`, BOB), [
    { mode: "live", pushed_at: null, due_at: null, fails: 0 },
  ]);
});

test("#770 saver: a content change pushes at most once per 120 s; the cron flushes the deferred one with the latest state", async () => {
  const t = setup();
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await putToken(t.deps, ALICE, saverCard(PHONE, "3"));
  await t.settle();
  assert.deepEqual(updates(t), [[tok("3"), "update", "5"]], "the catch-up");
  const t0 = t.clock.now;
  assert.equal(due(t)[0].pushed_at, t0, "the catch-up counts as the card's last push");

  t.clock.now = t0 + 30;
  await postSessions(t.deps, ALICE, sessions(2, [S("a", "working"), S("b", "idle")]));
  await t.settle();
  assert.deepEqual(updates(t), [], "30 s after the last push: deferred");
  assert.equal(due(t)[0].due_at, t0 + 120);
  t.clock.now = t0 + 60;
  const base = t.deps;
  t.deps = { ...base };
  const n = countSubrequests(t);
  await runCron(t.deps);
  t.deps = base;
  assert.deepEqual(n, { d1: 2, apns: 0 }, "a card due later costs the cron no step");
  t.clock.now = t0 + 90;
  await postSessions(t.deps, ALICE, sessions(3, [S("a", "working"), S("b", "working")]));
  await t.settle();
  t.clock.now = t0 + 119;
  await runCron(t.deps);
  assert.deepEqual(updates(t), [], "nothing before 120 s");
  assert.equal(due(t)[0].due_at, t0 + 120, "a second deferred change keeps the first due time");

  t.clock.now = t0 + 120;
  await runCron(t.deps);
  const [flush] = t.takeCalls();
  assert.equal(flush.body.aps.event, "update");
  assert.equal(flush.body.aps["content-state"].counts.working, 2, "the latest state, both changes in one wake");
  assert.equal(flush.body.aps["stale-date"], t0 + 120 + 3600);
  assert.deepEqual(due(t)[0], { token: tok("3"), mode: "saver", pushed_at: t0 + 120, due_at: null, fails: 0 });
  await runCron(t.deps);
  assert.deepEqual(updates(t), [], "flushed once");

  t.clock.now = t0 + 125;
  await postSessions(t.deps, ALICE, sessions(4, [S("a", "idle"), S("b", "working")]));
  t.clock.now = t0 + 180;
  await runCron(t.deps);
  assert.deepEqual(updates(t), []);
  t.clock.now = t0 + 240;
  await runCron(t.deps);
  assert.deepEqual(updates(t), [[tok("3"), "update", "5"]], "120 s after the flush");

  t.clock.now = t0 + 400;
  await postSessions(t.deps, ALICE, sessions(5, [S("a", "working"), S("b", "working")]));
  await t.settle();
  assert.deepEqual(updates(t), [[tok("3"), "update", "5"]], "a change 160 s after the last push goes at once");
  assert.equal(due(t)[0].due_at, null);
});

test("QA #605 INFO-1: a saver card sent at once (nothing due, no failures) records pushed_at, so the next change inside 120 s is deferred", async () => {
  const t = setup();
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await putToken(t.deps, ALICE, saverCard(PHONE, "3"));
  await t.settle();
  t.takeCalls();
  const t0 = t.clock.now;
  t.clock.now = t0 + 200;
  await postSessions(t.deps, ALICE, sessions(2, [S("a", "working"), S("b", "idle")]));
  await t.settle();
  assert.deepEqual(updates(t), [[tok("3"), "update", "5"]], "past its 120 s: at once");
  assert.deepEqual(due(t)[0], { token: tok("3"), mode: "saver", pushed_at: t0 + 200, due_at: null, fails: 0 }, "an ok with nothing due is still written");
  t.clock.now = t0 + 230;
  await postSessions(t.deps, ALICE, sessions(3, [S("a", "working"), S("b", "working")]));
  await t.settle();
  assert.deepEqual(updates(t), [], "30 s after that push: deferred, not live cadence");
  assert.equal(due(t)[0].due_at, t0 + 320);
});

test("#770 saver: a blocked edge pushes at once, entering (priority 10 + the alert) or leaving (priority 5); working <-> idle in the window is deferred", async () => {
  const t = setup();
  await putToken(t.deps, ALICE, { ...alertBody(PHONE, "1"), mode: "saver" });
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await putToken(t.deps, ALICE, saverCard(PHONE, "3"));
  await t.settle();
  t.takeCalls();
  t.clock.now += 10;
  await postSessions(t.deps, ALICE, sessions(2, [S("a", "working"), S("b", "idle")]));
  await t.settle();
  assert.deepEqual(updates(t), [], "deferred");
  t.clock.now += 10;
  await postSessions(t.deps, ALICE, sessions(3, [S("a", "working"), S("b", "blocked")]));
  await t.settle();
  const calls = t.takeCalls();
  assert.deepEqual(calls.map((c) => [c.token, c.headers["apns-push-type"], c.headers["apns-priority"]]).sort(), [
    [tok("1"), "alert", "10"],
    [tok("3"), "liveactivity", "10"],
  ]);
  assert.equal(calls.find((c) => c.token === tok("3")).body.aps["content-state"].counts.blocked, 1);
  assert.deepEqual(due(t)[0], { token: tok("3"), mode: "saver", pushed_at: t.clock.now, due_at: null, fails: 0 }, "the deferral it carried is cleared");
  const edgeAt = t.clock.now;
  t.clock.now += 10;
  await postSessions(t.deps, ALICE, sessions(4, [S("a", "idle"), S("b", "blocked")]));
  await t.settle();
  assert.deepEqual(updates(t), [], "working -> idle 10 s after a push, b still blocked: deferred");
  t.clock.now += 10;
  await postSessions(t.deps, ALICE, sessions(5, [S("a", "idle"), S("b", "working")]));
  await t.settle();
  const out = t.takeCalls();
  assert.deepEqual(out.map((c) => [c.token, c.headers["apns-push-type"], c.headers["apns-priority"]]), [[tok("3"), "liveactivity", "5"]], "answered: at once, inside the 120 s window, priority 5, no alert");
  assert.deepEqual(out[0].body.aps["content-state"].counts, { blocked: 0, working: 1, idle: 1, done: 0 }, "the deferred idle rides along");
  assert.ok(t.clock.now - edgeAt < 120);
  assert.equal(due(t)[0].due_at, null, "nothing left due");
  t.clock.now += 10;
  await postSessions(t.deps, ALICE, sessions(6, [S("a", "working"), S("b", "working")]));
  await t.settle();
  assert.deepEqual(updates(t), [], "idle -> working right after: paced again");
  await runCron(t.deps);
  assert.deepEqual(updates(t), []);
});

test("#770 saver: an agent-count-only change never pushes and defers nothing, on saver as on live", async () => {
  const t = setup();
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await putToken(t.deps, ALICE, saverCard(PHONE, "3"));
  await putToken(t.deps, ALICE, saverCard(PHONE2, "4", "live"));
  await t.settle();
  t.takeCalls();
  for (let i = 1; i <= 6; i++) {
    t.clock.now += i === 1 ? 10 : 60;
    await postSessions(t.deps, ALICE, sessions(1 + i, [S("a", "working", { agents: i })]));
    await t.settle();
    await runCron(t.deps);
  }
  assert.deepEqual(updates(t), []);
  assert.deepEqual(due(t).map((r) => r.due_at), [null, null]);
});

test("#770 mixed: one Mac feeds a live and a saver phone, each at its own cadence", async () => {
  const t = setup();
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await putToken(t.deps, ALICE, saverCard(PHONE, "3", "live"));
  await putToken(t.deps, ALICE, saverCard(PHONE2, "4", "saver"));
  await t.settle();
  t.takeCalls();
  const t0 = t.clock.now;
  t.clock.now = t0 + 30;
  await postSessions(t.deps, ALICE, sessions(2, [S("a", "working"), S("b", "idle")]));
  await t.settle();
  assert.deepEqual(updates(t), [[tok("3"), "update", "5"]], "live at once, saver deferred");
  t.clock.now = t0 + 60;
  await postSessions(t.deps, ALICE, sessions(3, [S("a", "working"), S("b", "working")]));
  await t.settle();
  assert.deepEqual(updates(t), [[tok("3"), "update", "5"]]);
  await runCron(t.deps);
  assert.deepEqual(updates(t), []);
  t.clock.now = t0 + 120;
  await runCron(t.deps);
  assert.deepEqual(updates(t), [[tok("4"), "update", "5"]], "the flush goes to the saver card only");
  t.clock.now = t0 + 130;
  await postSessions(t.deps, ALICE, sessions(4, [S("a", "blocked"), S("b", "working")]));
  await t.settle();
  assert.deepEqual(updates(t).sort(), [[tok("3"), "update", "10"], [tok("4"), "update", "10"]], "a blocked edge: both at once");
});

test("QA #600 INFO-2: a failed re-push is retried on the next cron, at most 3 sends in a row; a dead token is not hammered", async () => {
  const t = setup();
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await putToken(t.deps, ALICE, saverCard(PHONE, "3", "live"));
  await putToken(t.deps, ALICE, saverCard(PHONE2, "4", "saver"));
  await t.settle();
  t.takeCalls();
  let seq = 2;
  const minute = async () => {
    t.clock.now += 60;
    await beatAt(t, seq++);
    await runCron(t.deps);
    return updates(t).map(([token]) => token).sort();
  };
  t.clock.now += 3000 - 60;
  await beatAt(t, seq++);
  t.answers.set(tok("3"), { status: 500, reason: "InternalServerError" });
  t.answers.set(tok("4"), { status: 403, reason: "ExpiredProviderToken" }); // auth: our JWT, not the token
  assert.deepEqual(await minute(), [tok("3"), tok("4")], "the re-push, both fail");
  assert.deepEqual(due(t).map((r) => r.fails), [1, 1]);
  t.answers.delete(tok("4"));
  assert.deepEqual(await minute(), [tok("3"), tok("4")], "the next cron retries both, not 50 min later");
  assert.deepEqual(due(t).map((r) => [r.fails, r.due_at]), [[2, t.clock.now], [0, null]], "the saver card took it");
  assert.deepEqual(await minute(), [tok("3")], "third send in a row");
  assert.deepEqual(due(t)[0], { token: tok("3"), mode: "live", pushed_at: T0, due_at: null, fails: 3 }, "given up; pushed_at is the catch-up");
  for (let i = 0; i < 5; i++) assert.deepEqual(await minute(), [], "no more until the next real push");
  t.answers.delete(tok("3"));
  await postSessions(t.deps, ALICE, sessions(seq++, [S("a", "working"), S("b", "idle")]));
  await t.settle();
  assert.deepEqual(updates(t).map(([token]) => token).sort(), [tok("3"), tok("4")], "the saver card is past its 120 s too");
  assert.deepEqual(due(t)[0], { token: tok("3"), mode: "live", pushed_at: t.clock.now, due_at: null, fails: 0 }, "a success resets the count");
});

test("QA #600 INFO-2: a later paced change does not push a failed card's retry back to its 120 s slot", async () => {
  const t = setup();
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await putToken(t.deps, ALICE, saverCard(PHONE, "3"));
  await t.settle();
  t.takeCalls();
  const t0 = t.clock.now;
  t.clock.now = t0 + 10;
  t.answers.set(tok("3"), { status: 500, reason: "InternalServerError" });
  await postSessions(t.deps, ALICE, sessions(2, [S("a", "blocked")]));
  await t.settle();
  assert.deepEqual(updates(t), [[tok("3"), "update", "10"]], "the blocked edge, failed");
  t.answers.delete(tok("3"));
  t.clock.now = t0 + 20;
  await postSessions(t.deps, ALICE, sessions(3, [S("a", "blocked"), S("b", "idle")]));
  await t.settle();
  assert.deepEqual(updates(t), [], "paced (a stays blocked): deferred");
  assert.equal(due(t)[0].due_at, t0 + 10, "still due from the failure");
  t.clock.now = t0 + 60;
  await runCron(t.deps);
  const [c] = t.takeCalls();
  assert.equal(c.body.aps["content-state"].counts.idle, 1, "retried at the next cron with the latest state");
});

test("QA #600 INFO-2: a failed idle end keeps its card and is retried on the next cron; 3 failures drop it", async () => {
  for (const recovers of [true, false]) {
    const t = setup();
    await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
    await putToken(t.deps, ALICE, saverCard(PHONE, "3", "live"));
    await putToken(t.deps, ALICE, saverCard(PHONE2, "4", "saver"));
    await t.settle();
    t.takeCalls();
    await postSessions(t.deps, ALICE, sessions(2, [S("a", "idle")]));
    await t.settle();
    t.takeCalls();
    t.answers.set(tok("3"), { status: 500, reason: "InternalServerError" });
    let seq = 3;
    const minute = async (dt = 60) => {
      t.clock.now += dt;
      await beatAt(t, seq++);
      await runCron(t.deps);
      return t.takeCalls().map((c) => `${c.token[0]} ${c.body.aps.event}`).sort();
    };
    assert.deepEqual(await minute(600), ["3 end", "4 end"]);
    assert.deepEqual(due(t).map((r) => [r.token[0], r.fails]), [["3", 1]], "the ended card goes, the failed one stays");
    if (recovers) t.answers.delete(tok("3"));
    assert.deepEqual(await minute(), ["3 end"], "retried on the next cron");
    if (recovers) {
      assert.deepEqual(due(t), []);
    } else {
      assert.deepEqual(await minute(), ["3 end"]);
      assert.deepEqual(due(t), [], "the third failure drops it");
    }
    assert.deepEqual(await minute(), [], "nothing left to end");
  }
});

test("#770 budget: a cron over 6 Macs x 10 saver cards, all due and some failing, stays within 44 + 2 per run; none lost", async () => {
  const t = setup();
  const macs = Array.from({ length: 6 }, (_, k) => String(k + 1).repeat(64));
  const token = (p, k) => `${p}${k}`.repeat(32); // unique per card
  for (const m of macs) t.raw.prepare(`INSERT INTO devices VALUES (?, ?, ?, 0, 0)`).run(ALICE, m, "Mac");
  for (const [k, m] of macs.entries()) {
    await postSessions(t.deps, ALICE, { mac_id: m, seq: 1, sessions: [S("a", "working")] });
    for (let p = 0; p < 10; p++) {
      await putToken(t.deps, ALICE, { ...saverCard(phoneId(p), String(p), "saver", m), token: token(p, k) });
    }
  }
  await t.settle();
  t.takeCalls();
  const t0 = t.clock.now;
  t.clock.now = t0 + 30;
  for (const m of macs) await postSessions(t.deps, ALICE, { mac_id: m, seq: 2, sessions: [S("a", "working"), S("b", "idle")] });
  await t.settle();
  assert.deepEqual(t.takeCalls(), [], "60 cards deferred");
  for (let k = 0; k < 6; k++) t.answers.set(token(0, k), { status: 500, reason: "InternalServerError" }); // phone 0 fails everywhere
  const sends = new Map();
  const base = t.deps;
  let seq = 3;
  for (let run = 0; run < 8; run++) {
    t.clock.now = t0 + 120 + 60 * run;
    t.deps = base;
    for (const m of macs) await postSessions(t.deps, ALICE, { mac_id: m, seq, sessions: [S("a", "working"), S("b", "idle")] });
    seq++;
    t.deps = { ...base };
    const n = countSubrequests(t);
    await runCron(t.deps);
    const calls = t.takeCalls();
    for (const c of calls) sends.set(c.token, (sends.get(c.token) ?? 0) + 1);
    assert.ok(n.d1 + n.apns <= 44 + 2, `run ${run}: ${n.d1} + ${n.apns}`);
    assert.equal((n.d1 - 2) % 3, 0, `run ${run}: 2 up front + 3 queries per step, ${n.d1}`);
    assert.ok(n.apns <= ((n.d1 - 2) / 3) * 10, `run ${run}: at most the steps' due cards`);
  }
  t.deps = base;
  assert.equal(sends.size, 60, "every card got its deferred update");
  for (const [tk, c] of sends) assert.equal(c, tk.startsWith("0") ? 3 : 1, `${tk.slice(0, 2)}: ${c} sends`);
  assert.equal(t.rows(`SELECT COUNT(*) AS n FROM push_tokens WHERE due_at IS NOT NULL`)[0].n, 0, "nothing left due");
});

test("#770 budget: a paced post over 10 cards (5 live sent, 5 saver deferred, a failure) spends 5 D1 queries + 5 sends", async () => {
  const t = setup();
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  for (let p = 0; p < 10; p++) await putToken(t.deps, ALICE, saverCard(phoneId(p), String(p), p % 2 ? "saver" : "live"));
  await t.settle();
  t.takeCalls();
  t.clock.now += 30;
  t.answers.set(tok("0"), { status: 500, reason: "InternalServerError" });
  const n = countSubrequests(t);
  await postSessions(t.deps, ALICE, sessions(2, [S("a", "working"), S("b", "idle")]));
  await t.settle();
  assert.deepEqual(t.takeCalls().map((c) => c.token[0]).sort(), ["0", "2", "4", "6", "8"]);
  assert.deepEqual(n, { d1: 5, apns: 5 }, "device, load, upsert, card SELECT, one state batch");
  assert.ok(n.d1 + n.apns + SESSION_CHECK <= 50);
  const rows = t.rows(`SELECT token, due_at, fails FROM push_tokens WHERE kind = 'la_update' ORDER BY token`);
  assert.deepEqual(rows[0], { token: tok("0"), due_at: t.clock.now, fails: 1 }, "the failed live card is due next cron");
  assert.deepEqual(rows.filter((r) => r.due_at !== null).map((r) => r.token[0]), ["0", "1", "3", "5", "7", "9"]);
});

// ---- #1001 (QA #357, QA #403) -------------------------------------------------

test("#1001 QA #357: the cron's 8 h purge and its read of rotated cards search idx_push_tokens_kind, never scan push_tokens", async () => {
  const t = setup();
  const db = t.deps.db;
  const seen = [];
  t.deps.db = { ...db, prepare: (sql) => (seen.push(sql), db.prepare(sql)) };
  await runCron(t.deps);
  const plan = (marker) => {
    const sql = seen.find((s) => s.includes(marker));
    assert.ok(sql, marker);
    return t.raw.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...(sql.includes("?2") ? [0, 0] : [0])).map((r) => r.detail);
  };
  // The purge reads every la_update row (a card of an expired session goes too), never the rest.
  const purge = plan("SET kind = 'la_expired'");
  assert.ok(purge.some((d) => /^SEARCH push_tokens USING (COVERING )?INDEX idx_push_tokens_kind \(kind=\?/.test(d)), purge.join(" | "));
  assert.ok(!purge.some((d) => d.startsWith("SCAN")), purge.join(" | "));
  const read = plan("WHERE e.kind = 'la_expired'");
  assert.ok(read.some((d) => /^SEARCH e USING (COVERING )?INDEX idx_push_tokens_kind \(kind=\?\)/.test(d)), read.join(" | "));
  assert.ok(!read.some((d) => d.startsWith("SCAN")), read.join(" | "));
});

test("#1001 QA #357: two stale posts that load the same row before either writes both count", async () => {
  const t = setup();
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 5 });
  t.clock.now += 60; // a new window: both stale posts below load a count of 0
  interpose(t, "UPDATE push_macs SET rl_", () => postSessions(t.deps, ALICE, { mac_id: MAC, seq: 4 }));
  assert.equal((await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 3 })).status, 409);
  assert.deepEqual(t.rows(`SELECT seq, rl_window, rl_count FROM push_macs`), [{ seq: 5, rl_window: Math.floor(t.clock.now / 60), rl_count: 2 }]);
});

test("#1001 QA #357: a stale post landing between an accepted post's load and its upsert still counts", async () => {
  const t = setup();
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 5 }); // count 1 in this window
  interpose(t, "INSERT INTO push_macs", () => postSessions(t.deps, ALICE, { mac_id: MAC, seq: 4 })); // bumps no rev
  assert.equal((await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 6 })).status, 204);
  assert.deepEqual(t.rows(`SELECT seq, rl_count, rev FROM push_macs`), [{ seq: 6, rl_count: 3, rev: 2 }], "upsert went through first time");
});

// Alice's phones split across two sessions, so each row kind read for a push has one row under
// the session that expires (HASH[ALICE]) and one under a live one (H2):
// PHONE: alert 1, la_start 2 under HASH[ALICE], its card on MAC (3) under H2;
// PHONE2: alert 5, la_start 6 under H2, its card on MAC (7) under HASH[ALICE].
// d: expires_at - now. requireSession accepts expires_at = now, so d = 0 is live too.
test("#1001 QA #357: a session 1 s past expiry gets no push from a post and no start from the cron's restart; at or before expiry, it does", async () => {
  for (const d of [1, 0, -1]) {
    const live = d >= 0;
    const t = setup();
    t.raw.prepare(`INSERT INTO sessions VALUES (?, ?, 0, 0, NULL)`).run(H2, ALICE);
    t.raw.prepare(`INSERT INTO devices VALUES (?, ?, ?, 0, 0)`).run(ALICE, MAC2, "Other");
    const expiry = () =>
      t.raw.prepare(`UPDATE sessions SET expires_at = ? WHERE token_hash = ?`).run(t.clock.now + d, HASH[ALICE]);
    await registerPhone(t, PHONE, "1");
    await putToken(t.deps, ALICE, alertBody(PHONE2, "5"), H2);
    await putToken(t.deps, ALICE, startBody(PHONE2, "6"), H2);
    await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
    await putToken(t.deps, ALICE, cardBody(PHONE, MAC, "3"), H2);
    await putToken(t.deps, ALICE, cardBody(PHONE2, MAC, "7"));
    await t.settle();
    t.takeCalls();

    t.clock.now += 120;
    expiry();
    await postSessions(t.deps, ALICE, sessions(2, [S("a", "blocked")])); // card updates + alerts
    await postSessions(t.deps, ALICE, { mac_id: MAC2, seq: 1, sessions: [S("b", "working")] }); // push-to-start
    await t.settle();
    const post = [[tok("3"), "update"], [tok("5"), "alert"], [tok("6"), "start"]];
    if (live) post.push([tok("1"), "alert"], [tok("2"), "start"], [tok("7"), "update"]);
    assert.deepEqual(sent(t).sort(), post.sort(), `post, d: ${d}`);

    t.clock.now += 60; // past START_GAP_S
    expire(t);
    expiry();
    await runCron(t.deps);
    // Both cards end either way; an expired session's la_start (2) starts nothing. PHONE2's la_start
    // is a live session's, so its new card starts.
    const cron = [[tok("3"), "end"], [tok("7"), "end"], [tok("6"), "start"]];
    if (live) cron.push([tok("2"), "start"]);
    assert.deepEqual(sent(t).sort(), cron.sort(), `cron restart, d: ${d}`);
    assert.deepEqual(t.rows(`SELECT device_id FROM push_tokens WHERE kind IN ('la_update', 'la_expired')`), [], "both rotated cards dropped");
  }
});

// R1: PHONE's alert 1, la_start 2 and its card on MAC (3) under HASH[ALICE]; its card on MAC2 (4) under H2.
// Both Macs working, 120 s on (past START_GAP_S) with heartbeats; the MAC card has an update due.
async function expiringPhone(t, d) {
  t.raw.prepare(`INSERT INTO sessions VALUES (?, ?, 0, 0, NULL)`).run(H2, ALICE);
  t.raw.prepare(`INSERT INTO devices VALUES (?, ?, ?, 0, 0)`).run(ALICE, MAC2, "Other");
  await registerPhone(t, PHONE, "1");
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await postSessions(t.deps, ALICE, { mac_id: MAC2, seq: 1, sessions: [S("b", "working")] });
  await putToken(t.deps, ALICE, cardBody(PHONE, MAC, "3"));
  await putToken(t.deps, ALICE, cardBody(PHONE, MAC2, "4"), H2);
  await t.settle();
  t.clock.now += 120;
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 2 });
  await postSessions(t.deps, ALICE, { mac_id: MAC2, seq: 2 });
  t.takeCalls();
  t.raw.prepare(`UPDATE push_tokens SET due_at = ? WHERE token = ?`).run(t.clock.now, tok("3"));
  t.raw.prepare(`UPDATE sessions SET expires_at = ? WHERE token_hash = ?`).run(t.clock.now + d, HASH[ALICE]);
}
const cardRows = (t) => t.rows(`SELECT kind, token FROM push_tokens WHERE kind IN ('la_update', 'la_expired') ORDER BY token`);

test("#1001 R1: a card whose session expired 1 s ago is ended by the next cron, once, and nothing starts; at or before expiry it gets its update", async () => {
  for (const d of [-1, 0, 1]) {
    const t = setup();
    await expiringPhone(t, d);
    await runCron(t.deps);
    const calls = t.takeCalls();
    if (d < 0) {
      assert.deepEqual(calls.map((c) => [c.token, c.body.aps.event]), [[tok("3"), "end"]], "one end, no start");
      assert.equal(calls[0].body.aps["dismissal-date"], t.clock.now);
      assert.deepEqual(cardRows(t), [{ kind: "la_update", token: tok("4") }], "its row is gone; the live session's card is untouched");
    } else {
      assert.deepEqual(calls.map((c) => [c.token, c.body.aps.event]), [[tok("3"), "update"]], `d: ${d}: the due update`);
      assert.deepEqual(cardRows(t), [{ kind: "la_update", token: tok("3") }, { kind: "la_update", token: tok("4") }], `d: ${d}`);
    }
    t.clock.now += 60;
    await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 3 });
    await postSessions(t.deps, ALICE, { mac_id: MAC2, seq: 3 });
    t.raw.prepare(`UPDATE sessions SET expires_at = ? WHERE token_hash = ?`).run(t.clock.now + d, HASH[ALICE]); // same distance
    await runCron(t.deps);
    assert.deepEqual(sent(t), [], `d: ${d}: the second cron sends nothing`);
  }
});

test("#1001 R1: an expired session's card the budget defers is ended on a later cron, not lost", async () => {
  const t = setup();
  await expiringPhone(t, -1);
  t.deps.budget = 1; // a restart that only ends costs 2 (its end + the drop batch)
  await runCron(t.deps);
  assert.deepEqual(sent(t), []);
  assert.deepEqual(cardRows(t), [{ kind: "la_expired", token: tok("3") }, { kind: "la_update", token: tok("4") }], "waits as la_expired");
  delete t.deps.budget;
  t.clock.now += 60;
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 3 });
  await runCron(t.deps);
  assert.deepEqual(sent(t), [[tok("3"), "end"]]);
  assert.deepEqual(cardRows(t), [{ kind: "la_update", token: tok("4") }]);
});

test("#1001 R3: the post counter rolls over per minute window, on an accepted post and on a stale one", async () => {
  const t = setup();
  const win = () => Math.floor(t.clock.now / 60);
  const counter = () => t.rows(`SELECT rl_window, rl_count FROM push_macs`)[0];
  let seq = 0;
  const fill = async (n) => {
    for (let i = 0; i < n; i++) assert.equal((await postSessions(t.deps, ALICE, { mac_id: MAC, seq: ++seq })).status, 204, `#${seq}`);
    assert.equal((await postSessions(t.deps, ALICE, { mac_id: MAC, seq: ++seq })).status, 429);
  };
  await fill(RATE_PER_MIN);
  t.clock.now += 60;
  assert.equal((await postSessions(t.deps, ALICE, { mac_id: MAC, seq: ++seq })).status, 204);
  assert.deepEqual(counter(), { rl_window: win(), rl_count: 1 }, "an accepted post opens the new window at 1");
  await fill(RATE_PER_MIN - 1);
  t.clock.now += 60;
  assert.equal((await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 1 })).status, 409); // stale
  assert.deepEqual(counter(), { rl_window: win(), rl_count: 1 }, "a stale post opens the new window at 1");
  await fill(RATE_PER_MIN - 1);
});

// QA #403 D6: activity ids are per phone in practice, so only two phones posting the same one
// show what the device_id clauses decide.
const sameActivity = (c) => ({ ...cardBody(PHONE2, MAC, c), activity_id: cardBody(PHONE, MAC).activity_id });

test("#1001 QA #403: ROTATING is per phone: another phone's card of the same activity id is stored while this one's rotation waits", async () => {
  const t = setup();
  await waiting(t); // PHONE's card (3) is la_expired, waiting for its restart
  await putToken(t.deps, ALICE, sameActivity("8"));
  await t.settle();
  assert.deepEqual(t.rows(`SELECT device_id, token FROM push_tokens WHERE kind = 'la_update'`), [{ device_id: PHONE2, token: tok("8") }]);
});

test("#1001 QA #403: the carry is per phone: another phone's token of the same activity id stays off this one's la_expired row", async () => {
  const t = setup();
  await waiting(t);
  await putToken(t.deps, ALICE, sameActivity("8"));
  await t.settle();
  assert.deepEqual(t.rows(`SELECT device_id, token FROM push_tokens WHERE kind = 'la_expired'`), [{ device_id: PHONE, token: tok("3") }]);
  assert.deepEqual(sent(t), [[tok("8"), "update"]], "the other phone's card gets its catch-up");
});

// ---- #1014 -------------------------------------------------------------------

// What logout's ends (endCards) carry: no session list, offline.
const EMPTY_STATE = { v: 1, online: false, counts: { blocked: 0, working: 0, idle: 0, done: 0 }, sessions: [], more: 0 };
const ends = (t) => t.takeCalls().map((c) => [c.token, c.body.aps.event, c.body.aps["content-state"]]);
const cleanup = (t) => t.deps.db.batch(sessionCleanupStatements(t.deps.db, t.clock.now));
const heartbeats = async (t, seq) => {
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq });
  await postSessions(t.deps, ALICE, { mac_id: MAC2, seq });
};

test("#1014: an expired sign-in's card ends with an empty session list, as logout's; a live sign-in's 8 h rotation in the same run keeps the Mac's list", async () => {
  const t = setup();
  await expiringPhone(t, -1); // card 3 under the expired HASH[ALICE], card 4 on MAC2 under the live H2
  t.raw.prepare(`UPDATE push_tokens SET created_at = ? WHERE token = ?`).run(t.clock.now - ROTATE_AGE, tok("4"));
  await runCron(t.deps);
  const got = ends(t);
  assert.deepEqual(got.map(([token, event]) => [token, event]).sort(), [[tok("3"), "end"], [tok("4"), "end"]], "no start: la_start 2 is the expired session's");
  assert.deepEqual(got.find(([token]) => token === tok("3"))[2], EMPTY_STATE);
  const live = got.find(([token]) => token === tok("4"))[2];
  assert.equal(live.online, true);
  assert.deepEqual(live.sessions, [{ name: "b", state: "working" }], "the 8 h rotation end of a live sign-in: today's payload");
});

test("#1014: a card waiting as la_expired ends empty when its sign-in has expired by the time a later cron picks it up", async () => {
  // expired: the purge rotated it for its expired session and the budget deferred the end.
  // rotated: an 8 h rotation of a live sign-in, deferred; the sign-in expires before the pickup.
  for (const cause of ["expired", "rotated"]) {
    const t = setup();
    await expiringPhone(t, cause === "expired" ? -1 : 3600);
    if (cause === "rotated") t.raw.prepare(`UPDATE push_tokens SET created_at = ? WHERE token = ?`).run(t.clock.now - ROTATE_AGE, tok("3"));
    t.deps.budget = 1;
    await runCron(t.deps);
    assert.deepEqual(sent(t), [], cause);
    assert.deepEqual(cardRows(t), [{ kind: "la_expired", token: tok("3") }, { kind: "la_update", token: tok("4") }], `${cause}: waits`);
    delete t.deps.budget;
    t.clock.now += 60;
    await heartbeats(t, 3);
    t.raw.prepare(`UPDATE sessions SET expires_at = ? WHERE token_hash = ?`).run(t.clock.now - 1, HASH[ALICE]);
    await runCron(t.deps);
    assert.deepEqual(ends(t), [[tok("3"), "end", EMPTY_STATE]], cause);
    assert.deepEqual(cardRows(t), [{ kind: "la_update", token: tok("4") }], cause);
  }
});

const sessionRows = (t) => t.rows(`SELECT token_hash FROM sessions ORDER BY token_hash`).map((r) => r.token_hash);
const rowsOf = (t, hash) => t.rows(`SELECT kind, token FROM push_tokens WHERE token_hash = ? ORDER BY kind`, hash);

test("#1014 cleanup (a): a session that expired after the last minute cron keeps its card through the 03:00 cleanup; the next cron ends it, the next night takes the rest", async () => {
  const t = setup();
  await expiringPhone(t, -1); // no minute cron has run since the expiry
  const before = rowsOf(t, HASH[ALICE]);
  assert.deepEqual(before.map((r) => r.kind), ["alert", "la_start", "la_update"]);
  await cleanup(t);
  assert.deepEqual(sessionRows(t), [HASH[ALICE], H2, HASH[BOB]].sort(), "kept while its card row points at it");
  assert.deepEqual(rowsOf(t, HASH[ALICE]), before);
  await runCron(t.deps);
  assert.deepEqual(ends(t), [[tok("3"), "end", EMPTY_STATE]], "the card is ended, not left frozen");
  assert.deepEqual(rowsOf(t, HASH[ALICE]).map((r) => r.kind), ["alert", "la_start"], "the ended card's row is gone");
  t.clock.now += 86400;
  await cleanup(t);
  assert.deepEqual(sessionRows(t), [H2, HASH[BOB]].sort(), "the next night: the session goes");
  assert.deepEqual(rowsOf(t, HASH[ALICE]), [], "and its other rows");
  assert.deepEqual(cardRows(t), [{ kind: "la_update", token: tok("4") }], "the live session's card stays");
});

test("#1014 cleanup (b): a card the budget deferred as la_expired survives the 03:00 cleanup; a later cron ends it, the next night takes the session", async () => {
  const t = setup();
  await expiringPhone(t, -1);
  t.deps.budget = 1;
  await runCron(t.deps);
  assert.deepEqual(sent(t), []);
  assert.deepEqual(cardRows(t), [{ kind: "la_expired", token: tok("3") }, { kind: "la_update", token: tok("4") }]);
  await cleanup(t);
  assert.ok(sessionRows(t).includes(HASH[ALICE]), "kept while its la_expired row points at it");
  assert.deepEqual(cardRows(t), [{ kind: "la_expired", token: tok("3") }, { kind: "la_update", token: tok("4") }], "the waiting row survives");
  delete t.deps.budget;
  t.clock.now += 60;
  await heartbeats(t, 3);
  await runCron(t.deps);
  assert.deepEqual(ends(t), [[tok("3"), "end", EMPTY_STATE]]);
  t.clock.now += 86400;
  await cleanup(t);
  assert.deepEqual(sessionRows(t), [H2, HASH[BOB]].sort());
  assert.deepEqual(rowsOf(t, HASH[ALICE]), []);
});

test("#1014 cleanup: an expired session with no card row goes the same night with its tokens, though another session's card shows the same Mac", async () => {
  const t = setup();
  t.raw.prepare(`INSERT INTO sessions VALUES (?, ?, 0, 0, NULL)`).run(H2, ALICE);
  await registerPhone(t, PHONE, "1"); // alert 1, la_start 2 under HASH[ALICE]
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await putToken(t.deps, ALICE, cardBody(PHONE, MAC, "3"), H2); // the phone's card, under the live H2
  await t.settle();
  t.raw.prepare(`UPDATE sessions SET expires_at = ? WHERE token_hash = ?`).run(t.clock.now - 1, HASH[ALICE]);
  await cleanup(t);
  assert.deepEqual(sessionRows(t), [H2, HASH[BOB]].sort());
  assert.deepEqual(rowsOf(t, HASH[ALICE]), []);
  assert.deepEqual(cardRows(t), [{ kind: "la_update", token: tok("3") }]);
});

test("#1014 QA #764 INFO-1: the purge reads expired sessions and their tokens through indexes, never every la_update row", async () => {
  const t = setup();
  const db = t.deps.db;
  const seen = [];
  t.deps.db = { ...db, prepare: (sql) => (seen.push(sql), db.prepare(sql)) };
  await runCron(t.deps);
  const purges = seen.filter((s) => s.includes("SET kind = 'la_expired'"));
  assert.equal(purges.length, 2, "the age branch and the expired-session branch");
  const plan = (sql) => t.raw.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(0).map((r) => r.detail).join(" | ");
  const [old, signedOut] = purges.map(plan);
  assert.match(old, /^SEARCH push_tokens USING (COVERING )?INDEX idx_push_tokens_kind \(kind=\? AND created_at<\?\)$/, old);
  assert.match(signedOut, /SEARCH push_tokens USING INDEX idx_push_tokens_session \(token_hash=\?\)/, signedOut);
  assert.match(signedOut, /SEARCH sessions USING (COVERING )?INDEX idx_sessions_expires \(expires_at<\?\)/, signedOut);
  assert.doesNotMatch(signedOut, /idx_push_tokens_kind|SCAN/, signedOut);
});

test("#1014 round 2: a session with no card row whose expires_at is now survives the cleanup with its tokens; a second later the cleanup takes them", async () => {
  const t = setup();
  await registerPhone(t, PHONE, "1"); // alert 1, la_start 2 under HASH[ALICE]
  t.raw.prepare(`UPDATE sessions SET expires_at = ? WHERE token_hash = ?`).run(t.clock.now, HASH[ALICE]); // requireSession still accepts it
  await cleanup(t);
  assert.deepEqual(sessionRows(t), [HASH[ALICE], HASH[BOB]].sort(), "expires_at = now is not expired yet");
  assert.deepEqual(rowsOf(t, HASH[ALICE]).map((r) => r.kind), ["alert", "la_start"]);
  t.clock.now += 1;
  await cleanup(t);
  assert.deepEqual(sessionRows(t), [HASH[BOB]]);
  assert.deepEqual(rowsOf(t, HASH[ALICE]), []);
});

// ---- #1073: a lapse's and an offline post's failed end is retried like the other pushes -----

const FAIL500 = { status: 500, reason: "InternalServerError" };
const cardFails = (t) => t.rows(`SELECT token, fails FROM push_tokens WHERE kind = 'la_update' ORDER BY token`).map((r) => [r.token[0], r.fails]);
const endCalls = (t) => t.takeCalls().map((c) => `${c.token[0]} ${c.body.aps.event} ${c.body.aps["content-state"].online}`);

// A Mac with one working card (token 3) whose card end goes out: by a lapse, or by an offline post.
async function endedCard(t, via, fails = false) {
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await putToken(t.deps, ALICE, cardBody(PHONE, MAC, "3"));
  await t.settle();
  t.takeCalls();
  if (fails) t.answers.set(tok("3"), FAIL500); // after the catch-up update, which would count too
  if (via === "lapse") {
    t.clock.now += 180;
    await runCron(t.deps);
  } else {
    await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 2, offline: true });
    await t.settle();
  }
}

test("#1073: a failed lapse or offline end is retried on the next minute, at most 3 sends in a row; the card stays a card", async () => {
  for (const via of ["lapse", "offline"]) {
    const t = setup();
    await endedCard(t, via, true);
    assert.deepEqual(endCalls(t), ["3 end false"], `${via}: send 1`);
    assert.deepEqual(cardFails(t), [["3", 1]], `${via}: the failed end keeps its card, one failure counted`);
    for (const n of [2, 3]) {
      t.clock.now += 60;
      await runCron(t.deps);
      assert.deepEqual(endCalls(t), ["3 end false"], `${via}: send ${n}`);
      assert.deepEqual(cardFails(t), [["3", n]]);
    }
    for (let i = 0; i < 3; i++) {
      t.clock.now += 60;
      await runCron(t.deps);
      assert.deepEqual(endCalls(t), [], `${via}: stops after the bound`);
    }
    assert.deepEqual(cardFails(t), [["3", 3]], `${via}: kept at the bound, not dropped, not counted ended`);
  }
});

test("#1073: a success in between stops the retry and removes the card row", async () => {
  for (const via of ["lapse", "offline"]) {
    const t = setup();
    await endedCard(t, via, true);
    t.takeCalls();
    t.answers.delete(tok("3"));
    t.clock.now += 60;
    await runCron(t.deps);
    assert.deepEqual(endCalls(t), ["3 end false"], `${via}: the retry`);
    assert.deepEqual(cardFails(t), [], `${via}: ended, row gone`);
    t.clock.now += 60;
    await runCron(t.deps);
    assert.deepEqual(endCalls(t), [], `${via}: nothing more`);
  }
});

test("#1073: only a failed end of an offline Mac is retried: not a fresh card, a spent one, an update failure of a live Mac, an alert or a start token", async () => {
  const t = setup();
  await postSessions(t.deps, ALICE, { mac_id: MAC, seq: 1, offline: true });
  const row = (device, kind, act, c, fails) => {
    insertCard(t, [ALICE, device, kind, act, MAC, c, HASH[ALICE]]);
    t.raw.prepare(`UPDATE push_tokens SET fails = ? WHERE token = ?`).run(fails, tok(c));
  };
  row(PHONE, "la_update", "act-fresh", "3", 0); // never failed
  row(PHONE2, "la_update", "act-spent", "4", 3); // the bound reached
  row(PHONE, "alert", "", "5", 1);
  row(PHONE, "la_start", "", "6", 2);
  t.clock.now += 60;
  await runCron(t.deps);
  assert.deepEqual(endCalls(t), [], "nothing is pending");
  // A live Mac's failed update goes the flush way: an update, never an end.
  const live = setup();
  await postSessions(live.deps, ALICE, sessions(1, [S("a", "working")]));
  await putToken(live.deps, ALICE, cardBody(PHONE, MAC, "3"));
  await live.settle();
  live.takeCalls();
  live.answers.set(tok("3"), FAIL500);
  await postSessions(live.deps, ALICE, sessions(2, [S("a", "idle")]));
  await live.settle();
  live.takeCalls();
  live.clock.now += 60;
  await postSessions(live.deps, ALICE, { mac_id: MAC, seq: 3 });
  await runCron(live.deps);
  assert.deepEqual(live.takeCalls().map((c) => c.body.aps.event), ["update"]);
  // The one pending row among them is the only send.
  row(PHONE2, "la_update", "act-pending", "7", 1);
  t.clock.now += 60;
  await runCron(t.deps);
  assert.deepEqual(endCalls(t), ["7 end false"]);
});

test("#1073 budget: a worst-case minute of lapses and failed-end retries over 20 Macs x 3 cards stays within 44 + 2 subrequests; every end gets its 3 sends", async () => {
  const t = setup();
  const macs = Array.from({ length: 20 }, (_, i) => `${String(i).padStart(2, "0")}`.repeat(32));
  for (const [k, m] of macs.entries()) {
    t.raw.prepare(`INSERT INTO devices VALUES (?, ?, ?, 0, 0)`).run(ALICE, m, "Mac");
    t.clock.now = T0 + k;
    await postSessions(t.deps, ALICE, { mac_id: m, seq: 1, sessions: [S("a", "working")] });
    for (const ph of [PHONE, PHONE2, phoneId(3)]) await putToken(t.deps, ALICE, cardBody(ph, m, "3"));
  }
  await t.settle();
  t.takeCalls();
  t.answers.set(tok("3"), FAIL500); // every end fails
  t.clock.now = T0 + 600;
  const pending = () => t.rows(`SELECT COUNT(*) AS n FROM push_tokens WHERE kind = 'la_update' AND fails < 3`)[0].n;
  const base = t.deps;
  let runs = 0;
  let sends = 0;
  let mixed = false;
  while (pending() > 0) {
    t.deps = { ...base };
    const n = countSubrequests(t);
    const online = t.rows(`SELECT COUNT(*) AS n FROM push_macs WHERE online = 1`)[0].n;
    await runCron(t.deps);
    runs++;
    sends += n.apns;
    mixed ||= online > 0 && t.rows(`SELECT 1 FROM push_tokens WHERE fails > 1 LIMIT 1`).length > 0;
    assert.ok(n.d1 + n.apns <= 44 + 2, `run ${runs}: ${n.d1} + ${n.apns}`);
    t.clock.now += 60;
    assert.ok(runs < 40);
  }
  assert.equal(sends, 20 * 3 * 3, "60 cards, 3 sends each, no more");
  assert.ok(mixed, "a run retried while other Macs were still lapsing");
  assert.ok(runs >= 8, `${runs} runs: the budget was binding`);
});

// ---- #1022: rows the minute cron's online-Mac read visits ---------------------

const planOf = (raw, sql) => raw.prepare(`EXPLAIN QUERY PLAN ${sql}`).all().map((r) => r.detail);

test("#1022: the cron's online-Mac read counts each Mac's own cards once, through idx_push_tokens_mac; a quiet run costs 2 D1 subrequests", async () => {
  const t = setup();
  t.raw.prepare(`INSERT INTO devices VALUES (?, ?, ?, 0, 0)`).run(ALICE, MAC2, "Other");
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await postSessions(t.deps, ALICE, { mac_id: MAC2, seq: 1, sessions: [S("b", "working")] });
  await postSessions(t.deps, BOB, { mac_id: BOB_MAC, seq: 1, sessions: [S("c", "working")] });
  await putToken(t.deps, ALICE, cardBody(PHONE, MAC, "3"));
  await putToken(t.deps, ALICE, cardBody(PHONE2, MAC, "4"));
  await putToken(t.deps, ALICE, cardBody(PHONE, MAC2, "5"));
  await t.settle();
  t.takeCalls();
  const raw = (kind, email, device, mac, c) =>
    t.raw
      .prepare(`INSERT INTO push_tokens (email, device_id, kind, activity_id, mac_id, token, env, created_at, updated_at, token_hash)
        VALUES (?, ?, ?, ?, ?, ?, 'production', ?, ?, ?)`)
      .run(email, device, kind, `x-${c}`, mac, tok(c), t.clock.now, t.clock.now, HASH[email]);
  const seen = [];
  const base = t.deps;
  t.deps = { ...base, db: { ...base.db, prepare: (sql) => (seen.push(sql), base.db.prepare(sql)) } };
  const n = countSubrequests(t);
  await runCron(t.deps);
  assert.deepEqual(n, { d1: 2, apns: 0 }, "the purge batch and the online-Mac read; no step is due");
  const sql = seen.find((s) => s.includes("INDEXED BY idx_push_macs_online_seen"));
  assert.ok(sql);

  raw("la_expired", ALICE, PHONE2, MAC, "6"); // a rotated card is not a card
  raw("la_update", BOB, PHONE, MAC, "7"); // another account's row under the same mac_id string
  t.raw.prepare(`UPDATE push_tokens SET due_at = ? WHERE token = ?`).run(t.clock.now, tok("4"));
  t.raw.prepare(`UPDATE push_tokens SET due_at = ? WHERE token = ?`).run(t.clock.now + 1, tok("3")); // not yet due
  const got = t.raw
    .prepare(sql)
    .all(t.clock.now, t.clock.now - 3600)
    .map((r) => [r.email, r.mac_id, r.mac_name, r.cards, r.due])
    .sort();
  assert.deepEqual(got, [
    [ALICE, MAC2, "Other", 1, 0],
    [ALICE, MAC, "Studio", 2, 1],
    [BOB, BOB_MAC, "Bob's Mac", 0, 0],
  ].sort());

  // The plan's push_tokens steps, read step by step. Which table drives and how push_macs and
  // devices are read is the engine's choice (SQLite 3.53 and 3.54 differ under sqlite_stat1);
  // what #1022 needs is that t is read through (email, mac_id), once, and never by kind.
  const checkPlan = (label) => {
    const plan = planOf(t.raw, sql);
    const steps = plan.filter((d) => /^(SEARCH|SCAN) t\b/.test(d));
    const why = `${label}: ${plan.join(" | ")}`;
    assert.equal(steps.length, 1, why);
    assert.ok(steps[0].startsWith("SEARCH t USING INDEX idx_push_tokens_mac (email=? AND mac_id=?)"), why);
    // The offline-retry probe (#1073) is a correlated EXISTS on f, through the same index: allowed, and only that one.
    assert.ok(!plan.some((d) => d.includes("idx_push_tokens_kind") || (d.includes("SUBQUERY") && !d.startsWith("CORRELATED SCALAR SUBQUERY"))), why);
    // every() is true on an empty list: require the probe's SEARCH and no SCAN of f.
    const fSteps = plan.filter((d) => /^SEARCH f /.test(d));
    assert.ok(fSteps.length >= 1 && fSteps.every((d) => d.startsWith("SEARCH f USING INDEX idx_push_tokens_mac (email=? AND mac_id=?)")), why);
    assert.ok(!plan.some((d) => /^SCAN f\b/.test(d)), why);
    // #1283: the offline arm is bounded in time through 0012's index (no SCAN m, found by the "SEARCH m" or MULTI-INDEX steps).
    assert.ok(plan.some((d) => d.includes("idx_push_macs_online_seen")), why);
    assert.ok(!plan.some((d) => /^SCAN m\b/.test(d)), why);
  };
  // D1 has no sqlite_stat1 unless someone ran ANALYZE.
  checkPlan("fixture, no sqlite_stat1");
  // With stats, a table of a few rows is cheaper to scan whole (SQLite 3.54 does): judge it at
  // a size where a scan would cost, 1,000 more Macs and 5,000 more tokens of fake accounts.
  t.raw.exec("BEGIN");
  const addMac = t.raw.prepare(`INSERT INTO push_macs (email, mac_id, seq, last_seen, online) VALUES (?, ?, 1, 0, ?)`);
  const addTok = t.raw.prepare(`INSERT INTO push_tokens (email, device_id, kind, activity_id, mac_id, token, env, created_at, updated_at, token_hash)
    VALUES (?, ?, ?, ?, ?, ?, 'production', 0, 0, '')`);
  const fake = (i) => [`user${i % 500}@example.com`, `fake-mac-${i}`];
  for (let i = 0; i < 1000; i++) addMac.run(...fake(i), i % 3 ? 1 : 0);
  for (let j = 0; j < 5000; j++) addTok.run(fake(j % 1000)[0], `phone-${j}`, ["la_update", "alert", "la_start"][j % 3], `act-${j}`, fake(j % 1000)[1], `tok-${j}`);
  t.raw.exec("COMMIT");
  checkPlan("1,000 Macs, no sqlite_stat1");
  t.raw.exec("ANALYZE");
  checkPlan("1,000 Macs, sqlite_stat1");
});

test("#1283: an offline Mac is read for an hour after its last heartbeat, then not at all", async () => {
  for (const [late, sends] of [[0, ["3 end false"]], [1, []]]) {
    const t = setup();
    await endedCard(t, "offline", true);
    assert.deepEqual(endCalls(t), ["3 end false"]);
    const [{ last_seen }] = t.rows(`SELECT last_seen FROM push_macs`);
    t.clock.now = last_seen + 3600 + late; // the window's last second, then one past it
    await runCron(t.deps);
    assert.deepEqual(endCalls(t), sends, `late ${late}: the retry is sent only inside the window`);
    assert.deepEqual(cardFails(t), [["3", sends.length + 1]], `late ${late}: the card is kept either way`);
  }
});

test("#1089: a Mac's lapse still fires from its own last_seen, which every heartbeat writes", async () => {
  const t = setup();
  await registerPhone(t);
  await postSessions(t.deps, ALICE, sessions(1, [S("a", "working")]));
  await putToken(t.deps, ALICE, { device_id: PHONE, kind: "la_update", token: tok("3"), env: "production", activity_id: "act-1", mac_id: MAC });
  await t.settle();
  t.takeCalls();
  for (let seq = 2; seq < 6; seq++) {
    t.clock.now += 60;
    assert.equal((await postSessions(t.deps, ALICE, { mac_id: MAC, seq })).status, 204); // heartbeat
    assert.deepEqual(t.rows(`SELECT last_seen FROM push_macs`), [{ last_seen: t.clock.now }]);
    await runCron(t.deps);
  }
  assert.deepEqual(t.takeCalls().filter((c) => c.body.aps.event === "end"), [], "heartbeats keep the Mac online");
  t.clock.now += 180;
  await runCron(t.deps);
  assert.deepEqual(t.takeCalls().map((c) => c.body.aps.event), ["end"]);
  assert.deepEqual(t.rows(`SELECT online FROM push_macs`), [{ online: 0 }]);
});

// QA 822: the audit below sees only the texts this file's tests made the store prepare. A new
// prepare( in pushStore.mjs bumps SITES (and a new text must be listed in HEADS): red until both are
// updated on purpose, so a query no test runs is not left out of the audit unseen.
const PREPARE_SITES = 49; // #2775: +5, the channel rows in the purge and logout statements; +7 round 2 (mac token set, signed-out receipts)
const STORE_SQL_HEADS = [
  "DELETE FROM channel_macs WHERE email = ?1",
  "DELETE FROM channel_mac_tokens WHERE email = ?1",
  "DELETE FROM channel_mac_tokens WHERE token_hash = ?1",
  "INSERT INTO channel_messages (email, mac_id, dir, seq, id, k",
  "SELECT email, mac_id FROM channel_macs WHERE mac_token_hash ",
  "UPDATE channel_macs SET pull_cursor = MAX(pull_cursor, COALE",
  "DELETE FROM channel_macs WHERE email = ?1 AND mac_id = ?2",
  "DELETE FROM channel_macs WHERE mac_token_hash = ?1",
  "DELETE FROM channel_messages WHERE email = ?1",
  "DELETE FROM channel_messages WHERE email = ?1 AND mac_id = ?",
  "DELETE FROM devices WHERE email = ?1",
  "DELETE FROM devices WHERE email = ?1 AND device_id = ?2",
  "DELETE FROM push_macs WHERE email = ?1",
  "DELETE FROM push_macs WHERE email = ?1 AND mac_id = ?2",
  "DELETE FROM push_tokens WHERE NOT EXISTS (SELECT 1 FROM sess",
  "DELETE FROM push_tokens WHERE email = ?1",
  "DELETE FROM push_tokens WHERE email = ?1 AND +kind = 'la_upd",
  "DELETE FROM push_tokens WHERE email = ?1 AND device_id = ?2 ",
  "DELETE FROM push_tokens WHERE email = ?1 AND device_id IN ( ",
  "DELETE FROM push_tokens WHERE kind = 'la_ended' AND created_",
  "UPDATE OR REPLACE push_tokens SET kind = 'la_ended', fails =",
  "DELETE FROM push_tokens WHERE token_hash = ?1",
  "DELETE FROM sessions WHERE expires_at IS NOT NULL AND expire",
  "DELETE FROM sessions WHERE token_hash = ?1",
  "INSERT INTO push_macs (email, mac_id, seq, last_seen, online",
  "INSERT INTO push_tokens (email, device_id, kind, activity_id",
  "SELECT e.email, e.device_id, e.activity_id, e.token, e.env, ",
  "SELECT email, device_id, kind, activity_id, token, env FROM ",
  "SELECT email, device_id, kind, activity_id, token, env, mode",
  "SELECT m.email, m.mac_id, m.seq, m.last_seen, m.online, m.sn",
  "SELECT m.mac_id, m.online, m.last_seen, m.snapshot, m.starte",
  "SELECT m.seq, m.last_seen, m.online, m.snapshot, m.last_push",
  "SELECT name FROM devices WHERE email = ?1 AND device_id = ?2",
  "UPDATE OR REPLACE push_tokens SET kind = 'la_expired' WHERE ",
  "UPDATE push_macs SET online = ?3, snapshot = ?4, idle_since ",
  "UPDATE push_macs SET rl_count = CASE WHEN rl_window = ?3 THE",
  "UPDATE push_macs SET started_at = ?3, rev = rev + 1 WHERE em",
  "UPDATE push_tokens SET due_at = ?6 WHERE email = ?1 AND devi",
  "UPDATE push_tokens SET fails = MIN(fails + 1, ?6) WHERE emai",
  "UPDATE push_tokens SET fails = fails + 1, due_at = CASE WHEN",
  "UPDATE push_tokens SET mac_id = ?5, env = ?6, updated_at = ?",
  "UPDATE push_tokens SET pushed_at = ?6, due_at = NULL, fails ",
  "UPDATE push_tokens SET token = ?4, env = ?5, updated_at = ?6",
];
test("#1089 audit pin: the prepare( sites and the recorded SQL texts are the literal lists", () => {
  const src = readFileSync(new URL("../src/pushStore.mjs", import.meta.url), "utf8");
  const code = src.split("\n").filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l)).join("\n");
  assert.equal((code.match(/\bprepare\(/g) ?? []).length, PREPARE_SITES, "a prepare( site was added or removed: run it in a test, list its text, then update PREPARE_SITES");
  const heads = new Set([...STORE_SQL].map((s) => s.replace(/\s+/g, " ").trim().slice(0, 60)));
  assert.deepEqual([...heads].sort(), [...STORE_SQL_HEADS].sort());
});

// Runs last: it reads the SQL every test above made the store prepare.
// A plan line that scans a table. A co-routine over a subquery ("SCAN (subquery-3)", the
// window subquery of the signed-out receipt INSERT, #2775) reads no table itself.
const TABLE_SCAN = /^SCAN (?!CONSTANT ROW|\(subquery-\d+\))/;
test("#2775 plan audit: a subquery co-routine passes, a real table SCAN is still caught", () => {
  assert.ok(!TABLE_SCAN.test("SCAN (subquery-3)"));
  assert.ok(!TABLE_SCAN.test("SCAN CONSTANT ROW"));
  assert.ok(TABLE_SCAN.test("SCAN channel_messages"));
  assert.ok(TABLE_SCAN.test("SCAN m"));
  assert.ok(TABLE_SCAN.test("SCAN channel_macs USING INDEX idx_channel_macs_token"));
  const { raw } = setup();
  assert.ok(planOf(raw, "SELECT id FROM channel_messages WHERE body_json = ?1").some((d) => TABLE_SCAN.test(d)));
});
test("#1022 plan audit: no store query reads push_tokens by kind alone or scans a table, but the global ones", () => {
  const { raw } = setup(); // the migrations, no sqlite_stat1
  // Global by design: the rotated-card read takes every la_expired row (#1001); the daily
  // cleanup deletes tokens of vanished sessions (once a day, every row).
  const global = [/WHERE e\.kind = 'la_expired'/, /^DELETE FROM push_tokens WHERE NOT EXISTS \(SELECT 1 FROM sessions s/];
  const must = [
    "GROUP BY m.email, m.mac_id",
    "+kind = 'la_update' AND mac_id = ?2 AND NOT",
    "+kind = 'la_update' AND mac_id = ?2 AND due_at <= ?3",
    "+kind = 'alert'",
    "+s.kind = 'la_start'",
    "+kind IN ('la_update', 'la_expired') AND email = ?1 AND +kind = 'la_update'",
    "DELETE FROM push_tokens WHERE email = ?1 AND +kind = 'la_update' AND mac_id = ?2",
  ];
  for (const m of must) assert.ok([...STORE_SQL].some((s) => s.includes(m)), `not run in this file (run it whole): ${m}`);
  const bad = [];
  for (const sql of STORE_SQL) {
    if (global.some((g) => g.test(sql))) continue;
    const plan = planOf(raw, sql);
    if (plan.some((d) => /idx_push_tokens_kind \(kind=\?\)/.test(d) || TABLE_SCAN.test(d))) bad.push(`${sql.replace(/\s+/g, " ")}\n  ${plan.join(" | ")}`);
  }
  assert.deepEqual(bad, []);
});
