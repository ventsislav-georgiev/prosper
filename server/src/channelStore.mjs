// D1 side of the Prosper Remote emergency channel (#2775, design #2774 sections 2.1, 4, 5, 6.2, 13):
// the bodies of /channel/send, /feed, /macs, /pull, /post and /enroll, and the minute cron's purge.
// Plain .mjs so `node --test` drives it against node:sqlite with a fake APNs and a fake KV.
// deps = PushDeps (db, send, now, defer) + kv (KVNamespace: rate limits, the wake flag) + sign(message)
// -> base64url Ed25519 (channel.ts: signDetached with SUPPORTER_SIGNING_JWK).
//
// Trust (2.1, rulings of 2026-12-22): the email is always the requireSession email (never a body
// field); a down message needs a Bearer that owns an `alert` push token and is no enrolled Mac's
// mac_token_hash (403 not_a_phone); the target must be the account's devices row (403) and enrolled
// and enabled (409). Pull and post need the Bearer the Mac enrolled with (403 otherwise).
//
// Budget (Free plan, 50 subrequests a request; section 14, D1 rows read and written): a send is 2
// (requireSession) + gate + client_id read + insert + sign update (4 D1) + 2 KV (rate limit) + 3 KV
// (wake flag); a pull 2 + 2 D1 (the gate SELECT; the serve SELECT, batched with the one UPDATE only
// when the cursor moves or last_pull is a minute old); a post 2 + 3 D1 + 2 KV + one alert SELECT and
// one APNs send per phone (deferred); a signin post 2 + 2 D1 (3 when repeated or refused), no KV,
// and the same alert. Feed and pull read through the primary key (email, mac_id, dir, seq); the
// test file's plan audit fails on a scan.

import {
  parseSendRequest,
  parsePostRequest,
  parseEnroll,
  parsePull,
  parseFeedQuery,
  relayCanonical,
  downDecision,
  macDecision,
  alertText,
  channelAlertPayload,
  envelope,
  PURGE_S,
  PULL_MAX,
  SEND_LIMIT,
  SEND_WINDOW_S,
  POST_LIMIT,
  POST_WINDOW_S,
  SIGNIN_LIMIT,
  SIGNIN_WINDOW_S,
  SIGNIN_TTL_S,
  WAKE_LIMIT,
  WAKE_TTL_S,
} from "./channelLogic.mjs";
import { collapseId, cleanMacName } from "./pushLogic.mjs";
import { acctTag, ownsWakeId } from "./wakeId.mjs";
import { channelAlert, macTokenStatement, signedOutStatements, signedOutAlert } from "./pushStore.mjs";

const COLS = "email, mac_id, dir, seq, id, kind, client_id, body_json, relay_sig, created_at, purge_at";
// A row as read, FROM channel_messages m: a down row's state is derived from the Mac's pull_cursor.
const MSG = `m.email, m.mac_id, m.dir, m.seq, m.id, m.kind, m.client_id, m.body_json, m.relay_sig, m.created_at, m.purge_at,
  CASE WHEN m.dir = 'down' THEN CASE WHEN m.seq <= COALESCE((SELECT c.pull_cursor FROM channel_macs c
    WHERE c.email = m.email AND c.mac_id = m.mac_id), 0) THEN 'pulled' ELSE 'pending' END END AS state`;

const messageId = () => {
  const a = new Uint8Array(16);
  crypto.getRandomValues(a);
  return "m_" + [...a].map((b) => b.toString(16).padStart(2, "0")).join("");
};

const LAST_PULL_EVERY_S = 60; // section 14: last_pull is written at most once a minute per Mac
const ok = (status, body) => ({ status, body });
const fail = (status, error) => ({ status, body: { error } });

// The next seq of (email ?1, mac_id ?2, dir ?3): above every stored row and above the floor the
// purge recorded, so a purge that empties a mac's rows never lets a seq repeat.
const NEXT_SEQ = `MAX(
  COALESCE((SELECT MAX(seq) FROM channel_messages WHERE email = ?1 AND mac_id = ?2 AND dir = ?3), 0),
  COALESCE((SELECT CASE ?3 WHEN 'down' THEN down_seq ELSE up_seq END FROM channel_macs WHERE email = ?1 AND mac_id = ?2), 0)
) + 1`;

// The Mac's Bearer ?3 is the enrolled, enabled token of (?1, ?2) at the moment the statement runs.
const ENROLLED = (t) =>
  `EXISTS (SELECT 1 FROM channel_macs c WHERE c.email = ?1 AND c.mac_id = ?2 AND c.enabled = 1 AND c.mac_token_hash = ?${t})`;

async function byClientId(db, email, macId, dir, clientId) {
  return db
    .prepare(`SELECT ${MSG} FROM channel_messages m WHERE m.email = ?1 AND m.mac_id = ?2 AND m.dir = ?3 AND m.client_id = ?4`)
    .bind(email, macId, dir, clientId)
    .first();
}

/**
 * One row, seq assigned in the INSERT; a client_id already stored is no second row (4.1):
 * -> {row, created}. A conflict returns the stored row.
 */
async function insertMessage(deps, email, dir, v) {
  const { db } = deps;
  const now = deps.now();
  const id = messageId();
  const got = await db
    .prepare(
      `INSERT INTO channel_messages (${COLS})
       SELECT ?1, ?2, ?3, ${NEXT_SEQ}, ?4, ?5, ?6, ?7, NULL, ?8, ?9 WHERE true
       ON CONFLICT(email, mac_id, dir, client_id) DO NOTHING RETURNING seq`,
    )
    .bind(email, v.mac_id, dir, id, v.kind, v.client_id, v.body_json, now, now + PURGE_S)
    .first();
  if (got) {
    const row = { email, mac_id: v.mac_id, dir, seq: got.seq, id, kind: v.kind, client_id: v.client_id };
    return { row: { ...row, body_json: v.body_json, relay_sig: null, state: dir === "down" ? "pending" : null, created_at: now, purge_at: now + PURGE_S }, created: true };
  }
  const row = await byClientId(db, email, v.mac_id, dir, v.client_id);
  if (!row) throw new Error("channel: insert conflicted but no row holds the client_id");
  return { row, created: false };
}

/**
 * relay_sig for a down row that has none (a fresh row, or one whose signing failed before: the
 * client's retry with the same client_id heals it). Ed25519 is deterministic, so two signers agree.
 */
async function ensureSigned(deps, row) {
  if (row.relay_sig) return row;
  const sig = await deps.sign(await relayCanonical(row));
  await deps.db
    .prepare(`UPDATE channel_messages SET relay_sig = ?2 WHERE id = ?1 AND relay_sig IS NULL`)
    .bind(row.id, sig)
    .run();
  return { ...row, relay_sig: sig };
}

/** A KV counter as wake.ts: at `limit` hits the key refuses until its TTL (refreshed on each hit) lapses. */
async function rateLimited(kv, key, limit, ttl) {
  const count = parseInt((await kv.get(key)) ?? "0", 10);
  if (count >= limit) return true;
  await kv.put(key, String(count + 1), { expirationTtl: ttl });
  return false;
}

/**
 * Section 6.2: arm the Mac's remote-wake flag as POST /wake/:id does (wake.ts:59-63), under its
 * rate-limit key, only for a wake_id of this account. -> true when armed. Never throws: a send is
 * stored whatever happens here.
 */
export async function armWake(deps, email, wakeId) {
  try {
    if (!wakeId || !(await ownsWakeId(wakeId, email))) return false;
    if (await rateLimited(deps.kv, `rl:wake:${wakeId}`, WAKE_LIMIT, 900)) return false;
    await deps.kv.put(`wake:${wakeId}`, crypto.randomUUID(), { expirationTtl: WAKE_TTL_S });
    return true;
  } catch (e) {
    console.warn(`channel: wake flag not armed: ${e}`);
    return false;
  }
}

/** POST /channel/send (phone): kind send | list_request. 201 new, 200 a repeated client_id. */
export async function sendMessage(deps, email, tokenHash, body) {
  const p = parseSendRequest(body);
  if (p.error) return fail(400, p.error);
  const v = p.value;
  const { db } = deps;
  const gate = await db
    .prepare(
      `SELECT
         EXISTS (SELECT 1 FROM push_tokens t WHERE t.token_hash = ?2 AND t.email = ?1 AND +t.kind = 'alert') AS alert,
         EXISTS (SELECT 1 FROM channel_mac_tokens k WHERE k.token_hash = ?2) AS mac_token,
         EXISTS (SELECT 1 FROM devices d WHERE d.email = ?1 AND d.device_id = ?3) AS device,
         (SELECT enabled FROM channel_macs c WHERE c.email = ?1 AND c.mac_id = ?3) AS enabled,
         (SELECT wake_id FROM channel_macs c WHERE c.email = ?1 AND c.mac_id = ?3) AS wake_id`,
    )
    .bind(email, tokenHash, v.mac_id)
    .first();
  const denied = downDecision(gate);
  if (denied) return fail(denied.status, denied.error);
  const now = deps.now();
  const stored = await byClientId(db, email, v.mac_id, "down", v.client_id);
  if (stored) {
    try {
      return ok(200, { server_now: now, message: envelope(await ensureSigned(deps, stored)) });
    } catch (e) {
      console.error(`channel: relay_sig failed for ${stored.id}: ${e}`);
      return fail(503, "relay_unavailable");
    }
  }
  if (await rateLimited(deps.kv, `rl:chsend:${await acctTag(email)}:${v.mac_id}`, SEND_LIMIT, SEND_WINDOW_S)) {
    return fail(429, "rate_limited");
  }
  const { row, created } = await insertMessage(deps, email, "down", v);
  let signed;
  try {
    signed = await ensureSigned(deps, row);
  } catch (e) {
    // Roll the new row back, so the phone's retry (same client_id) makes a fresh one. If the
    // rollback fails too, the row stays unsigned: no pull serves it, and the retry signs it.
    console.error(`channel: relay_sig failed for ${row.id}: ${e}`);
    if (created) {
      await db
        .prepare(`DELETE FROM channel_messages WHERE id = ?1 AND relay_sig IS NULL`)
        .bind(row.id)
        .run()
        .catch((d) => console.error(`channel: rollback of ${row.id} failed: ${d}`));
    }
    return fail(503, "relay_unavailable");
  }
  if (created) await armWake(deps, email, gate.wake_id);
  return ok(created ? 201 : 200, { server_now: now, message: envelope(signed) });
}

// The highest down seq of (?1, ?2), the purge floor included.
const HEAD = `MAX(COALESCE((SELECT MAX(seq) FROM channel_messages WHERE email = ?1 AND mac_id = ?2 AND dir = 'down'), 0),
  COALESCE((SELECT down_seq FROM channel_macs WHERE email = ?1 AND mac_id = ?2), 0))`;

/** The Mac side's gate: devices row, enrolment, the Bearer's match, and (post) the named down id. */
async function macGate(db, email, macId, tokenHash, ref = null) {
  return db
    .prepare(
      `SELECT
         EXISTS (SELECT 1 FROM devices d WHERE d.email = ?1 AND d.device_id = ?2) AS device,
         (SELECT name FROM devices d WHERE d.email = ?1 AND d.device_id = ?2) AS name,
         (SELECT enabled FROM channel_macs c WHERE c.email = ?1 AND c.mac_id = ?2) AS enabled,
         EXISTS (SELECT 1 FROM channel_macs c WHERE c.email = ?1 AND c.mac_id = ?2 AND c.mac_token_hash = ?3) AS token_ok,
         EXISTS (SELECT 1 FROM channel_messages m WHERE m.email = ?1 AND m.mac_id = ?2 AND m.dir = 'down' AND m.id = ?4) AS ref_ok,
         COALESCE((SELECT pull_cursor FROM channel_macs c WHERE c.email = ?1 AND c.mac_id = ?2), 0) AS pull_cursor,
         (SELECT last_pull FROM channel_macs c WHERE c.email = ?1 AND c.mac_id = ?2) AS last_pull,
         ${HEAD} AS head`,
    )
    .bind(email, macId, tokenHash, ref ?? "")
    .first();
}

/**
 * POST /channel/pull (Mac): the signed down rows above max(after, the stored cursor), at most
 * PULL_MAX, in seq order, never one past purge_at; `after` acknowledges every row up to it (the
 * cursor is the ack). Section 14: read-only unless the cursor moves (after above it, clamped to the
 * head) or last_pull is a minute old; then one UPDATE of the Mac's row does both. Every statement
 * re-checks the enrolment, so a disable that lands while the pull is in flight serves nothing.
 */
export async function pull(deps, email, tokenHash, body) {
  const p = parsePull(body);
  if (p.error) return fail(400, p.error);
  const { mac_id, after } = p.value;
  const { db } = deps;
  const gate = await macGate(db, email, mac_id, tokenHash);
  const denied = macDecision(gate);
  if (denied) return fail(denied.status, denied.error);
  const now = deps.now();
  const cursor = Math.max(gate.pull_cursor, Math.min(after, gate.head)); // never past a seq that exists
  const stale = gate.last_pull === null || now - gate.last_pull >= LAST_PULL_EVERY_S;
  const serve = db
    .prepare(
      `SELECT ${MSG} FROM channel_messages m WHERE m.email = ?1 AND m.mac_id = ?2 AND m.dir = 'down' AND m.seq > ?4
       AND m.relay_sig IS NOT NULL AND m.purge_at > ?5 AND ${ENROLLED(3)} ORDER BY m.seq LIMIT ${PULL_MAX}`,
    )
    .bind(email, mac_id, tokenHash, cursor, now);
  let served;
  if (cursor > gate.pull_cursor || stale) {
    const [, rows] = await db.batch([
      db
        .prepare(
          `UPDATE channel_macs SET pull_cursor = MAX(pull_cursor, ?4), last_pull = ?5
           WHERE email = ?1 AND mac_id = ?2 AND enabled = 1 AND mac_token_hash = ?3`,
        )
        .bind(email, mac_id, tokenHash, cursor, now),
      serve,
    ]);
    served = rows.results;
  } else {
    served = (await serve.all()).results;
  }
  return ok(200, { server_now: now, head: gate.head, messages: served.map(envelope) });
}

/**
 * #2939, kind signin: one push "A sign-in is asked for" per request id, decided in D1. The id is kept as
 * the client_id of a row in its own dir 'signin', which no feed, pull or cursor reads, so the unique
 * index makes a repeat no second row whatever client_id the post carries. The same statement counts the
 * last hour: past SIGNIN_LIMIT nothing is stored and the Mac gets 409, because its outbox drops a 4xx but
 * holds every later message back while it retries a 429. Logs name the kind and the result only.
 */
async function postSignin(deps, email, v, name) {
  const { db } = deps;
  const now = deps.now();
  const { for: id } = JSON.parse(v.body_json);
  const row = await db
    .prepare(
      `INSERT INTO channel_messages (${COLS})
       SELECT ?1, ?2, ?3, ${NEXT_SEQ}, ?4, ?5, ?6, '{}', NULL, ?7, ?8
       WHERE COALESCE((SELECT created_at FROM channel_messages WHERE email = ?1 AND mac_id = ?2 AND dir = ?3
         ORDER BY seq DESC LIMIT 1 OFFSET ${SIGNIN_LIMIT - 1}), 0) <= ?9
       ON CONFLICT(email, mac_id, dir, client_id) DO NOTHING RETURNING seq`,
    )
    .bind(email, v.mac_id, "signin", messageId(), v.kind, id, now, now + PURGE_S, now - SIGNIN_WINDOW_S)
    .first();
  if (!row) {
    return (await byClientId(db, email, v.mac_id, "signin", id)) ? ok(200, { server_now: now, id }) : fail(409, "signin_limit");
  }
  deps.defer(
    (async () => {
      try {
        const text = alertText(v.kind, {});
        const payload = channelAlertPayload(v.mac_id, name, id, text, v.kind);
        await channelAlert(deps, email, payload, await collapseId(v.mac_id, id), 10, now + SIGNIN_TTL_S);
      } catch {
        console.warn("channel: signin alert failed");
      }
    })(),
  );
  return ok(201, { server_now: now, id });
}

/** POST /channel/post (Mac): receipt | reply | prompt | sessions | signin. Alerts the account's phones. */
export async function postMessage(deps, email, tokenHash, body) {
  const p = parsePostRequest(body);
  if (p.error) return fail(400, p.error);
  const v = p.value;
  const { db } = deps;
  const gate = await macGate(db, email, v.mac_id, tokenHash, v.ref);
  const denied = macDecision(gate);
  if (denied) return fail(denied.status, denied.error);
  if (v.kind === "signin") return postSignin(deps, email, v, cleanMacName(gate.name));
  if (v.ref !== null && !gate.ref_ok) return fail(400, "unknown_for");
  const now = deps.now();
  const stored = await byClientId(db, email, v.mac_id, "up", v.client_id);
  if (stored) return ok(200, { server_now: now, message: envelope(stored) });
  if (await rateLimited(deps.kv, `rl:chpost:${await acctTag(email)}:${v.mac_id}`, POST_LIMIT, POST_WINDOW_S)) {
    return fail(429, "rate_limited");
  }
  const { row, created } = await insertMessage(deps, email, "up", v);
  if (created && v.kind === "sessions") {
    // The relay keeps only the newest session list per Mac (4.3).
    await db
      .prepare(`DELETE FROM channel_messages WHERE email = ?1 AND mac_id = ?2 AND dir = 'up' AND kind = 'sessions' AND seq < ?3`)
      .bind(email, v.mac_id, row.seq)
      .run();
  }
  const text = created ? alertText(v.kind, JSON.parse(v.body_json)) : null;
  if (text) {
    // Deferred and caught: a failed push leaves the row stored and the post a 201 (the phone reads the feed).
    const name = cleanMacName(gate.name);
    deps.defer(
      (async () => {
        try {
          const payload = channelAlertPayload(v.mac_id, name, row.id, text);
          await channelAlert(deps, email, payload, await collapseId(v.mac_id, row.id), text.sound ? 10 : 5);
        } catch (e) {
          console.warn(`channel: alert for ${row.id} failed: ${e}`);
        }
      })(),
    );
  }
  return ok(created ? 201 : 200, { server_now: now, message: envelope(row) });
}

/** GET /channel/feed (phone): both directions after their own cursors, never a row past purge_at. */
export async function feed(deps, email, query) {
  const p = parseFeedQuery(query);
  if (p.error) return fail(400, p.error);
  const q = p.value;
  const { db } = deps;
  const now = deps.now();
  const [device, rows, mac] = await db.batch([
    db.prepare(`SELECT 1 AS ok FROM devices WHERE email = ?1 AND device_id = ?2`).bind(email, q.mac_id),
    // Each direction in its own seq order and limit, so a cursor never skips a row of its direction.
    db
      .prepare(
        `SELECT * FROM (SELECT ${MSG} FROM channel_messages m WHERE m.email = ?1 AND m.mac_id = ?2 AND m.dir = 'up' AND m.seq > ?3
           AND m.purge_at > ?5 ORDER BY m.seq LIMIT ?6)
         UNION ALL
         SELECT * FROM (SELECT ${MSG} FROM channel_messages m WHERE m.email = ?1 AND m.mac_id = ?2 AND m.dir = 'down' AND m.seq > ?4
           AND m.purge_at > ?5 ORDER BY m.seq LIMIT ?6)`,
      )
      .bind(email, q.mac_id, q.after_up, q.after_down, now, q.limit),
    db.prepare(`SELECT last_pull FROM channel_macs WHERE email = ?1 AND mac_id = ?2`).bind(email, q.mac_id),
  ]);
  if (!device.results.length) return fail(403, "forbidden");
  const messages = rows.results
    .sort((a, b) => a.created_at - b.created_at || (a.dir === b.dir ? a.seq - b.seq : a.dir === "down" ? -1 : 1))
    .map(envelope);
  return ok(200, { server_now: now, last_pull: mac.results[0]?.last_pull ?? null, messages });
}

/** GET /channel/macs (phone): the account's enrolled Macs that are still devices rows (13.2). */
export async function listMacs(deps, email) {
  const { results } = await deps.db
    .prepare(
      `SELECT c.mac_id, d.name, c.enabled, c.last_pull FROM channel_macs c
       JOIN devices d ON d.email = c.email AND d.device_id = c.mac_id WHERE c.email = ?1 ORDER BY d.name, c.mac_id`,
    )
    .bind(email)
    .all();
  return ok(200, {
    server_now: deps.now(),
    macs: results.map((r) => ({ mac_id: r.mac_id, name: cleanMacName(r.name), enabled: r.enabled === 1, last_pull: r.last_pull })),
  });
}

/**
 * POST /channel/enroll (Mac): {mac_id, enabled, wake_id?}. The caller's Bearer becomes the Mac's
 * mac_token_hash (a re-signed-in Mac replaces the old one). -> {ok, enabled, down_seq}: the highest
 * down seq, so a Mac whose saved cursor is past it (its rows were purged with the device) resets.
 */
export async function enroll(deps, email, tokenHash, body) {
  const p = parseEnroll(body);
  if (p.error) return fail(400, p.error);
  const v = p.value;
  const { db } = deps;
  const g = await db
    .prepare(
      `SELECT EXISTS (SELECT 1 FROM devices WHERE email = ?1 AND device_id = ?2) AS device,
         EXISTS (SELECT 1 FROM push_tokens t WHERE t.token_hash = ?3 AND t.email = ?1 AND +t.kind = 'alert') AS alert`,
    )
    .bind(email, v.mac_id, tokenHash)
    .first();
  if (g.alert) return fail(403, "not_a_mac"); // a phone's Bearer never becomes a Mac's
  if (!g.device) return fail(403, "forbidden");
  const now = deps.now();
  // A disable answers the Mac's pending sends with mac_signed_out receipts and moves the cursor past them.
  const off = v.enabled ? [] : signedOutStatements(db, (t) => `${t}.email = ?1 AND ${t}.mac_id = ?2`, [email, v.mac_id], now);
  const out = await db.batch([
    ...off,
    macTokenStatement(db, tokenHash, email, now),
    db
      .prepare(
        `INSERT INTO channel_macs (email, mac_id, enabled, wake_id, mac_token_hash) VALUES (?1, ?2, ?3, ?4, ?5)
         ON CONFLICT(email, mac_id) DO UPDATE SET enabled = excluded.enabled, wake_id = excluded.wake_id,
           mac_token_hash = excluded.mac_token_hash`,
      )
      .bind(email, v.mac_id, v.enabled ? 1 : 0, v.wake_id, tokenHash),
    db
      .prepare(
        `SELECT ${HEAD} AS head`,
      )
      .bind(email, v.mac_id),
  ]);
  const head = out.at(-1);
  if (off.length && out[0].meta?.changes > 0) deps.defer(signedOutAlert(deps, email, v.mac_id, now));
  return ok(200, { ok: true, enabled: v.enabled, down_seq: head.results[0]?.head ?? 0 });
}

/**
 * The daily cron ("0 3 * * *", index.ts; section 14: not the minute cron, not per request): record each touched mac's highest seq as its floor, then delete every
 * row whose purge_at has come, in one batch. Reads filter purge_at > now too, so a lagging delete
 * never serves an overdue row.
 */
export function channelPurgeStatements(db, now) {
  const top = (dir) =>
    `COALESCE((SELECT MAX(m.seq) FROM channel_messages m WHERE m.email = channel_macs.email
       AND m.mac_id = channel_macs.mac_id AND m.dir = '${dir}'), 0)`;
  return [
    db
      .prepare(
        `UPDATE channel_macs SET down_seq = MAX(down_seq, ${top("down")}), up_seq = MAX(up_seq, ${top("up")})
         WHERE EXISTS (SELECT 1 FROM channel_messages p WHERE p.email = channel_macs.email
           AND p.mac_id = channel_macs.mac_id AND p.purge_at <= ?1)`,
      )
      .bind(now),
    db.prepare(`DELETE FROM channel_messages WHERE purge_at <= ?1`).bind(now),
  ];
}
