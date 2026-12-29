// D1 side of live session status (#521): the bodies of POST/DELETE /push/tokens,
// POST /push/sessions and the every-minute cron, plus the push-row purges used by
// account.ts, auth.ts (logout) and the daily cleanup. Plain .mjs so `node --test`
// drives it against node:sqlite with a fake APNs. deps = {db: D1Database,
// send(push) -> "ok"|"drop"|"auth"|"error", now() -> unix seconds, defer(promise),
// budget?: subrequests per cron run, APNs + D1}. Every query is scoped by the session email.
//
// Free plan: 50 subrequests per invocation, D1 queries (a batch is one) and APNs
// fetches alike. A post spends at most 2 (requireSession) + 9 D1 (device, 2 x load and
// upsert, card/start/alert SELECTs, one drop batch that also writes the cards' #770
// send state) + 20 sends (per phone: one card update or start, one alert); a cron run,
// 2 + its budget. A la_start post with a new token: 2 + the upsert batch, the Mac SELECT,
// M starts (M <= DEVICE_LIMIT Macs of the account), one drop + started_at batch: under 50
// unless DEVICE_LIMIT goes past ~45.

import {
  parseTokenBody,
  parseDeleteBody,
  parseSessionsBody,
  reduceSessions,
  contentState,
  laPayload,
  startPayload,
  alertPayload,
  collapseId,
  cleanMacName,
  emptyMac,
  wantsCard,
  planCron,
  RATE_PER_MIN,
  LA_MAX_AGE_S,
  ROTATE_LEAD_S,
  OFFLINE_DISMISS_S,
  MAX_PHONES,
  CRON_BUDGET,
  SAVER_GAP_S,
  SEND_TRIES,
  sendNow,
} from "./pushLogic.mjs";
import { alertText, channelAlertPayload } from "./channelLogic.mjs";

const NO_CONTENT = { status: 204 };
const TOKEN_COLS = "email, device_id, kind, activity_id, token, env";
// A card's #770 send state: its mode, last update APNs took, when one is due, failures in a row.
const CARD_COLS = `${TOKEN_COLS}, mode, pushed_at, due_at, fails`;
const ROW_KEY = `email = ?1 AND device_id = ?2 AND kind = ?3 AND activity_id = ?4 AND token = ?5`;
const MAC_COLS =
  "m.seq, m.last_seen, m.online, m.snapshot, m.last_push_at, m.last_alert, m.idle_since, m.started_at, m.blocked, m.rev";
// Binds ?1 email, ?2 device_id, ?4 activity_id: that activity's card is being rotated out.
const OFFLINE_RETRY_WINDOW_S = 3600;
const ROTATING = `EXISTS (SELECT 1 FROM push_tokens x WHERE x.email = ?1 AND x.device_id = ?2
  AND x.kind = 'la_expired' AND x.activity_id = ?4)`;
// QA #357: the row's session has expired (expires_at < now: requireSession still accepts
// expires_at = now). Such a row gets no push; the cron rotates its card out, which ends it; the
// 03:00 cleanup deletes the rest. A row with no sessions row at all (pre-0007 '' rows, gone at
// 0007's first cleanup) is not expired. ?n binds now.
const EXPIRED = (t, n) => `EXISTS (SELECT 1 FROM sessions z WHERE z.token_hash = ${t}.token_hash AND z.expires_at < ?${n})`;
const LIVE = (t, n) => `NOT ${EXPIRED(t, n)}`;

/** The Mac's display name, or null when mac_id is not an activated device of `email`. */
async function macName(db, email, macId) {
  const row = await db
    .prepare(`SELECT name FROM devices WHERE email = ?1 AND device_id = ?2`)
    .bind(email, macId)
    .first();
  return row ? cleanMacName(row.name) : null;
}

const fromRow = (r) => ({
  seq: r.seq,
  last_seen: r.last_seen,
  online: !!r.online,
  sessions: JSON.parse(r.snapshot),
  last_push_at: r.last_push_at,
  last_alert: JSON.parse(r.last_alert),
  idle_since: r.idle_since,
  started_at: r.started_at,
  blocked: JSON.parse(r.blocked),
});

async function loadMac(db, email, macId) {
  const row = await db
    .prepare(`SELECT ${MAC_COLS}, m.rl_window, m.rl_count FROM push_macs m WHERE m.email = ?1 AND m.mac_id = ?2`)
    .bind(email, macId)
    .first();
  return row ? { mac: fromRow(row), rev: row.rev, rl_window: row.rl_window, rl_count: row.rl_count } : null;
}

// #1022: an account's rows filter kind as +kind. Without sqlite_stat1 the planner takes
// idx_push_tokens_kind (kind=?) over the account's own index for `kind = '...'` and reads that
// kind's rows of every account; +kind leaves it the email-led indexes (test: the plan audit).
async function tokens(db, now, where, ...binds) {
  const { results } = await db
    .prepare(`SELECT ${CARD_COLS} FROM push_tokens WHERE email = ?1 AND ${where} AND ${LIVE("push_tokens", binds.length + 1)}`)
    .bind(...binds, now)
    .all();
  return results;
}

/** Push-to-start targets: la_start tokens of phones holding no la_update for this Mac. */
async function startTokens(db, email, macId, now) {
  const { results } = await db
    .prepare(
      `SELECT ${TOKEN_COLS} FROM push_tokens s WHERE s.email = ?1 AND +s.kind = 'la_start'
       AND NOT EXISTS (SELECT 1 FROM push_tokens u WHERE u.email = s.email
         AND u.device_id = s.device_id AND u.kind = 'la_update' AND u.mac_id = ?2) AND ${LIVE("s", 3)}`,
    )
    .bind(email, macId, now)
    .all();
  return results;
}

async function dropTokens(db, rows, also = []) {
  if (!rows.length && !also.length) return;
  await db.batch([
    ...rows.map((r) =>
      db.prepare(`DELETE FROM push_tokens WHERE ${ROW_KEY}`).bind(r.email, r.device_id, r.kind, r.activity_id, r.token),
    ),
    ...also,
  ]);
}

/**
 * Send every push; tokens APNs calls dead (410, BadDeviceToken, DeviceTokenNotForTopic)
 * are deleted, together with `alsoDrop`, in one batch (one subrequest) that also runs
 * the statements also(results), built from what APNs answered.
 */
export async function deliver(deps, pushes, alsoDrop = [], also = () => []) {
  const results = await Promise.all(pushes.map((p) => deps.send(p)));
  const dead = pushes.filter((_, i) => results[i] === "drop").map((p) => p.row);
  await dropTokens(deps.db, [...alsoDrop, ...dead], also(results)); // a row twice is deleted once
  return results;
}

/**
 * started_at = now for every Mac a push-to-start just went out for without an edge, so
 * an edge in the next START_GAP_S does not start a second card on the same phone before
 * its update token lands (#546 round 3). It bumps rev like every writer of the row, so a
 * post that loaded the row before re-reduces with it. Only starts APNs answered "ok"
 * count (#548): a dropped or failed one shows no card, so a bump would only hold back
 * the next edge start.
 */
function startedStatements(db, pushes, results, now) {
  const keys = new Set();
  pushes.forEach(({ row, payload: { aps } }, i) => {
    if (results[i] === "ok" && aps.event === "start") keys.add(JSON.stringify([row.email, aps.attributes.mac_id]));
  });
  return [...keys].map((k) =>
    db
      .prepare(`UPDATE push_macs SET started_at = ?3, rev = rev + 1 WHERE email = ?1 AND mac_id = ?2`)
      .bind(...JSON.parse(k), now),
  );
}

const laPush = (row, priority, payload) => ({ row, pushType: "liveactivity", priority, payload });

const keyed = (st, r, ...more) => st.bind(r.email, r.device_id, r.kind, r.activity_id, r.token, ...more);

/**
 * #770 / QA #600 INFO-2: the card rows' send state after `cards` went out as the first
 * pushes, results[i] for cards[i], plus the `deferred` saver rows. ok: pushed_at = now,
 * nothing due (a live row known to hold nothing to clear is not written). error or auth:
 * due now, so the next cron sends again, unless that was the SEND_TRIES-th failure in a row. A deferred row is
 * due 120 s after its last update. With `ending` (the cron's idle end) a failed end keeps
 * its row, failures counted, so the next cron ends it again; every other row goes. With `keep`
 * (a lapse or offline end) a failed end keeps its row at every count, capped at SEND_TRIES: the
 * retry stops there (it only reads 0 < fails < SEND_TRIES) but the card is still a card, so the
 * Mac's return updates it instead of starting a second one beside it.
 * #1939: an end APNs took ("ok") keeps the token as la_ended, not deleted: "ok" is not "shown",
 * and a phone that never applied the end still holds that card when the next one registers.
 */
function cardStatements(db, cards, results, deferred, now, ending = false, keep = false) {
  const out = [];
  cards.forEach((r, i) => {
    const res = results[i];
    const failed = res === "error" || res === "auth";
    if (ending) {
      out.push(
        failed && (keep || r.fails + 1 < SEND_TRIES)
          ? keyed(db.prepare(`UPDATE push_tokens SET fails = MIN(fails + 1, ?6) WHERE ${ROW_KEY}`), r, SEND_TRIES)
          : res === "ok"
            ? keyed(db.prepare(`UPDATE OR REPLACE push_tokens SET kind = 'la_ended', fails = 0, due_at = NULL WHERE ${ROW_KEY}`), r)
            : keyed(db.prepare(`DELETE FROM push_tokens WHERE ${ROW_KEY}`), r),
      );
    } else if (failed) {
      const sql = `UPDATE push_tokens SET fails = fails + 1, due_at = CASE WHEN fails + 1 < ?7 THEN ?6 END WHERE ${ROW_KEY}`;
      out.push(keyed(db.prepare(sql), r, now, SEND_TRIES));
    } else if (res === "ok" && (r.mode === "saver" || r.due_at !== null || r.fails !== 0)) {
      out.push(keyed(db.prepare(`UPDATE push_tokens SET pushed_at = ?6, due_at = NULL, fails = 0 WHERE ${ROW_KEY}`), r, now));
    }
  });
  for (const r of deferred) {
    if (r.due_at != null) continue; // already due
    out.push(keyed(db.prepare(`UPDATE push_tokens SET due_at = ?6 WHERE ${ROW_KEY}`), r, r.pushed_at + SAVER_GAP_S));
  }
  return out;
}

/** Turn the intents of reduceSessions/cronStep into APNs pushes. */
async function dispatch(deps, email, macId, name, mac, push, now) {
  const { db } = deps;
  const cs = contentState(mac.sessions, mac.online);
  const pushes = [];
  // A flush takes only the cards with an update due.
  let where = push.flush ? `+kind = 'la_update' AND mac_id = ?2 AND due_at <= ?3` : `+kind = 'la_update' AND mac_id = ?2`;
  if (push.end?.again) where += ` AND fails > 0 AND fails < ${SEND_TRIES}`; // only the failed ends
  const la = push.end || push.update ? await tokens(db, now, where, email, macId, ...(push.flush ? [now] : [])) : [];
  const cards = push.end ? la : la.filter((row) => sendNow(row, push, now));
  const deferred = push.end ? [] : la.filter((row) => !cards.includes(row));
  for (const row of cards) {
    // First in `pushes`: cardStatements reads their results by index.
    pushes.push(
      push.end
        ? laPush(row, 5, laPayload("end", cs, now, { "dismissal-date": push.end.dismissal }))
        : laPush(row, push.priority, laPayload("update", cs, now)),
    );
  }
  if (push.start) {
    for (const row of await startTokens(db, email, macId, now)) {
      pushes.push(laPush(row, push.priority, startPayload(cs, now, macId, name)));
    }
  }
  if (push.alerts.length) {
    // One alert per phone per post, whatever the number of sessions entering blocked.
    const payload = alertPayload(macId, name, push.alerts);
    const id = await collapseId(macId, push.alerts.length > 1 ? undefined : push.alerts[0].name);
    for (const row of await tokens(db, now, `+kind = 'alert'`, email)) {
      pushes.push({ row, pushType: "alert", priority: 10, payload, collapseId: id });
    }
  }
  // An ended activity takes no more updates; the cron's idle end keeps a failed one to retry.
  const ending = !!push.end?.retry;
  await deliver(deps, pushes, push.end && !ending ? la : [], (sent) =>
    push.end && !ending ? [] : cardStatements(db, cards, sent, deferred, now, ending, !!push.end?.keep),
  );
}

/** POST /push/tokens. tokenHash = the session's token_hash: logout and expiry take the row. */
export async function putToken(deps, email, body, tokenHash) {
  const p = parseTokenBody(body);
  if (p.error) return { status: 400, error: p.error };
  const v = p.value;
  const { db } = deps;
  let name = null;
  if (v.kind === "la_update") {
    name = await macName(db, email, v.mac_id);
    if (name === null) return { status: 403, error: "forbidden" };
  }
  const now = deps.now();
  // Two statements so the first one's changes say "new row or new token value" (#546):
  // iOS re-posts the same la_start token on every launch, and that must start nothing.
  // Inside the batch's transaction, so two posts of one new token count it once.
  // An activity whose la_expired row waits for its restart is no card again (#548).
  const upsert = db
    .prepare(
      `INSERT INTO push_tokens (email, device_id, kind, activity_id, mac_id, token, env, created_at, updated_at, token_hash)
       SELECT ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?8, ?9 WHERE ?3 != 'la_update' OR NOT ${ROTATING}
       ON CONFLICT(email, device_id, kind, activity_id) DO UPDATE SET token = excluded.token
       WHERE push_tokens.token != excluded.token`,
    )
    .bind(email, v.device_id, v.kind, v.activity_id, v.mac_id, v.token, v.env, now, tokenHash);
  const stmts = [
    upsert,
    db
      .prepare(
        `UPDATE push_tokens SET mac_id = ?5, env = ?6, updated_at = ?7, token_hash = ?8, mode = ?9
         WHERE email = ?1 AND device_id = ?2 AND kind = ?3 AND activity_id = ?4`,
      )
      .bind(email, v.device_id, v.kind, v.activity_id, v.mac_id, v.env, now, tokenHash, v.mode), // #770: every post sets the mode, a new row's too
    // At most MAX_PHONES install ids per account: past that, the least recently
    // updated phones go with all their rows, so a reinstalled phone always gets in.
    // max(0, ...): a negative LIMIT is no limit in SQLite.
    db
      .prepare(
        `DELETE FROM push_tokens WHERE email = ?1 AND device_id IN (
           SELECT device_id FROM push_tokens WHERE email = ?1 AND device_id != ?2
           GROUP BY device_id ORDER BY MAX(updated_at), device_id
           LIMIT max(0, (SELECT COUNT(DISTINCT device_id) FROM push_tokens WHERE email = ?1) - ?3))`,
      )
      .bind(email, v.device_id, MAX_PHONES),
  ];
  // A card being rotated out that re-posts (iOS rotates its token any time) is no newer
  // card: its new token goes to the la_expired row, so the restart's end reaches it.
  const carry = db
    .prepare(
      `UPDATE push_tokens SET token = ?4, env = ?5, updated_at = ?6, token_hash = ?7
       WHERE email = ?1 AND device_id = ?2 AND kind = 'la_expired' AND activity_id = ?3`,
    )
    .bind(email, v.device_id, v.activity_id, v.token, v.env, now, tokenHash);
  // One card per phone per Mac: a newer activity replaces any older one's token. #1939: and an
  // la_ended card of an older activity (its end may never have been applied: a relaunch's offline
  // end lost at APNs) is ended again, so the new card never sits beside a frozen copy. This
  // activity's own la_ended row goes unended: it re-posted, so it is live and a card again.
  const OLD = `email = ?1 AND device_id = ?2 AND mac_id = ?3 AND NOT ${ROTATING}`;
  const older = db
    .prepare(`SELECT ${TOKEN_COLS} FROM push_tokens WHERE ${OLD} AND +kind = 'la_ended' AND activity_id != ?4`)
    .bind(email, v.device_id, v.mac_id, v.activity_id);
  if (v.kind === "la_update") {
    stmts.unshift(
      older,
      db
        .prepare(`DELETE FROM push_tokens WHERE ${OLD} AND ((+kind = 'la_update' AND activity_id != ?4) OR +kind = 'la_ended')`)
        .bind(email, v.device_id, v.mac_id, v.activity_id),
      carry,
    );
  }
  const res = await db.batch(stmts);
  const rotating = v.kind === "la_update" && res[stmts.indexOf(carry)].meta.changes;
  if (v.kind === "la_update" && !rotating) {
    const old = res[stmts.indexOf(older)].results;
    const cs = contentState([], false);
    if (old.length) deps.defer(deliver(deps, old.map((row) => laPush(row, 5, laPayload("end", cs, now, { "dismissal-date": now })))));
    deps.defer(catchUp(deps, email, v, name, now));
  }
  if (v.kind === "la_start" && res[stmts.indexOf(upsert)].meta.changes) deps.defer(startPhone(deps, email, v, now));
  return NO_CONTENT;
}

/** The Mac columns wantsCard/restartStep read; null when the LEFT JOIN found no Mac. */
const liveMac = (r) =>
  r.online === null ? null : { online: !!r.online, last_seen: r.last_seen, sessions: JSON.parse(r.snapshot), started_at: r.started_at };

const startPush = (row, macId, macName, sessions, now) =>
  laPush(row, 5, startPayload(contentState(sessions), now, macId, cleanMacName(macName)));

/**
 * A new or changed la_start token (#546: install, reinstall, rotation, re-login): the
 * phone gets no card until the next edge otherwise, so push-to-start it now on every
 * Mac that wants a card and on which it holds none. started_at is not checked (the
 * token itself is the per-phone guard) but is bumped for each Mac started: a second
 * card from an edge seconds later is worse than holding back, for 60 s, an edge start
 * for the account's other card-less phones.
 */
async function startPhone(deps, email, v, now) {
  const { results } = await deps.db
    .prepare(
      `SELECT m.mac_id, m.online, m.last_seen, m.snapshot, m.started_at, d.name AS mac_name
       FROM push_macs m JOIN devices d ON d.email = m.email AND d.device_id = m.mac_id
       WHERE m.email = ?1 AND m.online = 1 AND NOT EXISTS (SELECT 1 FROM push_tokens u
         WHERE u.email = ?1 AND u.device_id = ?2 AND u.kind = 'la_update' AND u.mac_id = m.mac_id)`,
    )
    .bind(email, v.device_id)
    .all();
  const row = { email, device_id: v.device_id, kind: v.kind, activity_id: v.activity_id, token: v.token, env: v.env };
  const pushes = [];
  for (const r of results) {
    const mac = liveMac(r);
    if (!wantsCard(mac, now)) continue;
    pushes.push(startPush(row, r.mac_id, r.mac_name, mac.sessions, now));
  }
  await deliver(deps, pushes, [], (sent) => startedStatements(deps.db, pushes, sent, now));
}

/**
 * A card just registered its update token: bring it to the current state at once,
 * since the Mac may have changed since the push-to-start. A Mac that is offline (or
 * never posted) has no status to show, so the card ends instead.
 */
async function catchUp(deps, email, v, name, now) {
  const mac = (await loadMac(deps.db, email, v.mac_id))?.mac ?? emptyMac();
  const row = { email, device_id: v.device_id, kind: v.kind, activity_id: v.activity_id, token: v.token, env: v.env };
  if (mac.online) {
    // Its send state as any update's: a saver card's 120 s count from here, a failure retries.
    // due_at/fails were not read, so an ok is always written (it clears a pending retry).
    const card = { ...row, mode: v.mode };
    await deliver(deps, [laPush(row, 5, laPayload("update", contentState(mac.sessions), now))], [], (sent) =>
      cardStatements(deps.db, [card], sent, [], now),
    );
  } else {
    const cs = contentState([], false);
    await deliver(deps, [laPush(row, 5, laPayload("end", cs, now, { "dismissal-date": now + OFFLINE_DISMISS_S }))], [row]);
  }
}

// Cards a request path ends before it deletes their rows (#573): at most this many. The
// worst path, deleteAccount: 2 (requireSession) + the wake-key sweep (2 KV lists + 2
// deletes per devTag; devTags are client-chosen, so DEVICE_LIMIT does not bound it) + SELECT
// + END_MAX sends + one batch (drops and the purge) = 24 + the sweep, of 50. The sweep runs
// first (QA #431 I1), so an overflow fails before the batch and a retry still has its
// session. ponytail: past the cap a row goes without its end (10 phones x 2+ Macs);
// page the ends over defer() if accounts ever hold that many cards.
export const END_MAX = 20;

/**
 * End every card (la_update, la_expired) that `where` selects before a request path
 * deletes its row (#573), so no card stays on a lock screen when the phone's own end
 * fails. Same payload as restart()'s end of an old card, through deliver(): a dead token
 * is dropped, a failed send blocks nothing; also() runs in the drop batch.
 */
async function endCards(deps, where, binds, also) {
  const { results } = await deps.db
    .prepare(`SELECT ${TOKEN_COLS} FROM push_tokens WHERE +kind IN ('la_update', 'la_expired') AND ${where} LIMIT ${END_MAX}`)
    .bind(...binds)
    .all();
  const now = deps.now();
  const cs = contentState([], false);
  const ends = results.map((row) => laPush(row, 5, laPayload("end", cs, now, { "dismissal-date": now })));
  await deliver(deps, ends, [], also);
}

/**
 * DELETE /push/tokens. kind la_update also takes the la_expired row of that activity
 * (#546 round 3): a dismissal while its rotation waits sticks, no restart. With kind
 * omitted the phone's cards are ended first (#573); a kind la_update DELETE is a
 * dismissal the phone already ended.
 */
export async function deleteTokens(deps, email, body) {
  const p = parseDeleteBody(body);
  if (p.error) return { status: 400, error: p.error };
  const v = p.value;
  const del = deps.db
    .prepare(
      `DELETE FROM push_tokens WHERE email = ?1 AND device_id = ?2
       AND (?3 IS NULL OR kind = ?3 OR (?3 = 'la_update' AND kind IN ('la_expired', 'la_ended')))
       AND (?4 IS NULL OR activity_id = ?4)`,
    )
    .bind(email, v.device_id, v.kind, v.activity_id);
  if (v.kind === null) {
    await endCards(deps, `email = ?1 AND device_id = ?2 AND (?3 IS NULL OR activity_id = ?3)`, [email, v.device_id, v.activity_id], () => [del]);
  } else {
    await del.run();
  }
  return NO_CONTENT;
}

/**
 * POST /push/sessions. The upsert is conditional on the rev it loaded: when the cron
 * (a lapse) or another post wrote the row in between, this post reloads and reduces
 * once more, so it never overwrites a write it did not see.
 */
export async function postSessions(deps, email, body) {
  const now = deps.now();
  const p = parseSessionsBody(body, now);
  if (p.error) return { status: 400, error: p.error };
  const v = p.value;
  const { db } = deps;
  const name = await macName(db, email, v.mac_id);
  if (name === null) return { status: 403, error: "forbidden" };

  const win = Math.floor(now / 60);
  for (let attempt = 0; attempt < 2; attempt++) {
    const stored = await loadMac(db, email, v.mac_id);
    const count = stored && stored.rl_window === win ? stored.rl_count : 0;
    if (count >= RATE_PER_MIN) return { status: 429, error: "rate_limited" };

    const r = reduceSessions(stored?.mac ?? null, v, now);
    if (!r) {
      // Stale seq: ignored, but it still counts against the rate limit. The counter
      // alone is not rev-guarded (bumping rev here would let a stream of stale posts
      // starve the cron's lapse of this Mac); it is incremented in SQL, so two
      // concurrent posts both count (QA #357).
      await db
        .prepare(
          `UPDATE push_macs SET rl_count = CASE WHEN rl_window = ?3 THEN rl_count + 1 ELSE 1 END, rl_window = ?3
           WHERE email = ?1 AND mac_id = ?2`,
        )
        .bind(email, v.mac_id, win)
        .run();
      // #1074: 409 with the stored seq, so a Mac whose seq restarted below it (a reinstall
      // after a fast clock) jumps past it at once. A Mac build before #1074 takes it like a 5xx.
      return { status: 409, error: "stale_seq", seq: stored.mac.seq };
    }
    const m = r.mac;
    // rl_count counts in SQL: a stale post's increment bumps no rev, so the guard below does not see it.
    const res = await db
      .prepare(
        `INSERT INTO push_macs (email, mac_id, seq, last_seen, online, snapshot, last_push_at,
           last_alert, idle_since, started_at, rl_window, rl_count, blocked, rev)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, 1)
         ON CONFLICT(email, mac_id) DO UPDATE SET
           seq = excluded.seq, last_seen = excluded.last_seen, online = excluded.online,
           snapshot = excluded.snapshot, last_push_at = excluded.last_push_at,
           last_alert = excluded.last_alert, idle_since = excluded.idle_since,
           started_at = excluded.started_at, rl_window = excluded.rl_window,
           rl_count = CASE WHEN push_macs.rl_window = excluded.rl_window THEN push_macs.rl_count + 1 ELSE 1 END,
           blocked = excluded.blocked, rev = push_macs.rev + 1
         WHERE push_macs.rev = ?14`,
      )
      .bind(
        email,
        v.mac_id,
        m.seq,
        m.last_seen,
        m.online ? 1 : 0,
        JSON.stringify(m.sessions),
        m.last_push_at,
        JSON.stringify(m.last_alert),
        m.idle_since,
        m.started_at,
        win,
        count + 1,
        JSON.stringify(m.blocked),
        stored ? stored.rev : -1, // no row loaded: a row inserted meanwhile never matches
      )
      .run();
    if (res.meta.changes) {
      deps.defer(dispatch(deps, email, v.mac_id, name, m, r.push, now));
      return NO_CONTENT;
    }
  }
  return { status: 503, error: "busy" }; // lost twice: the Mac resends on its next change or heartbeat (#523)
}

/**
 * The every-minute cron: lapse silent Macs, end idle cards, restart expired ones,
 * flush due updates (#770: saver deferrals, failed sends), re-push old ones.
 */
export async function runCron(deps) {
  const { db } = deps;
  const now = deps.now();
  // iOS ends every Live Activity after 8 h, and its frozen card can stay on the Lock
  // Screen for hours after. So a card is rotated ROTATE_LEAD_S before that (#546): the
  // row stops being an la_update (no update goes to it, the next edge can start a
  // card) and stays as la_expired until a restart step has ended the old card and,
  // where the Mac still wants one, push-started a new one; a restart the budget
  // defers is never lost.
  // A card whose session has expired is rotated out the same way, so the restart ends it
  // (with an empty list, #1014); its la_start is not read (LIVE on s), so nothing starts again on it.
  // One batch: the purge and the read of every expired card (one subrequest).
  // Rows read (D1 bills them; #1014, QA #764 INFO-1): two UPDATEs, each on its own index. The
  // first reads only la_update rows past the rotation age (idx_push_tokens_kind on kind, created_at).
  // The second reads only the sessions expired and not yet cleaned up (0010's idx_sessions_expires)
  // and the push_tokens rows under their token_hash (idx_push_tokens_session); +kind keeps the
  // planner off idx_push_tokens_kind, which would read every la_update row. So a run reads old
  // cards + expired sessions + their tokens, not the live cards. The one-UPDATE form before it
  // (created_at <= ? OR EXISTS expired session) read every la_update row plus one sessions row
  // each, every minute: the OR kept created_at from narrowing it, whatever 0009's comment says.
  const [, , { results: expired }] = await db.batch([
    db
      .prepare(`UPDATE OR REPLACE push_tokens SET kind = 'la_expired' WHERE kind = 'la_update' AND created_at <= ?1`)
      .bind(now - (LA_MAX_AGE_S - ROTATE_LEAD_S)),
    db
      .prepare(
        `UPDATE OR REPLACE push_tokens SET kind = 'la_expired'
         WHERE +kind = 'la_update' AND token_hash IN (SELECT token_hash FROM sessions WHERE expires_at < ?1)`,
      )
      .bind(now),
    db.prepare(
      `SELECT e.email, e.device_id, e.activity_id, e.token, e.env, e.mac_id, e.created_at,
         s.token AS start_token, s.env AS start_env, m.online, m.last_seen, m.snapshot, m.started_at,
         d.name AS mac_name, ${EXPIRED("e", 1)} AS signed_out,
         EXISTS (SELECT 1 FROM push_tokens u WHERE u.email = e.email AND u.device_id = e.device_id
           AND u.kind = 'la_update' AND u.mac_id = e.mac_id AND u.activity_id != e.activity_id) AS has_card
       FROM push_tokens e
       LEFT JOIN push_tokens s ON s.email = e.email AND s.device_id = e.device_id AND s.kind = 'la_start' AND ${LIVE("s", 1)}
       LEFT JOIN push_macs m ON m.email = e.email AND m.mac_id = e.mac_id
       LEFT JOIN devices d ON d.email = e.email AND d.device_id = e.mac_id
       WHERE e.kind = 'la_expired'`,
    ).bind(now),
  ]);
  // An offline Mac is read only for OFFLINE_RETRY_WINDOW_S after its last heartbeat (#1283, 0012's
  // idx_push_macs_online_seen); a failed end not retried by then is still ended by the 8 h rotation.
  // Rows read (#1022): each online Mac, its devices row and its cards once, through
  // idx_push_tokens_mac. +t.kind keeps the planner off idx_push_tokens_kind: without
  // sqlite_stat1 it took that index for the two COUNT subqueries this replaced, so every online
  // Mac read every la_update row of every account twice a minute (100 Macs: 20,200 rows a run).
  const { results } = await db
    .prepare(
      `SELECT m.email, m.mac_id, ${MAC_COLS}, d.name AS mac_name,
         COUNT(t.mac_id) AS cards, COUNT(CASE WHEN t.due_at <= ?1 THEN 1 END) AS due,
         COUNT(CASE WHEN t.fails > 0 AND t.fails < ${SEND_TRIES} THEN 1 END) AS pending
       FROM push_macs m INDEXED BY idx_push_macs_online_seen LEFT JOIN devices d ON d.email = m.email AND d.device_id = m.mac_id
       LEFT JOIN push_tokens t ON t.email = m.email AND +t.kind = 'la_update' AND t.mac_id = m.mac_id
       WHERE m.online = 1 OR (m.online = 0 AND m.last_seen >= ?2 AND EXISTS (SELECT 1 FROM push_tokens f WHERE f.email = m.email
         AND f.mac_id = m.mac_id AND +f.kind = 'la_update' AND f.fails > 0 AND f.fails < ${SEND_TRIES}))
       GROUP BY m.email, m.mac_id`,
    )
    .bind(now, now - OFFLINE_RETRY_WINDOW_S)
    .all();
  // One invocation serves every account, so its subrequests are budgeted (a run past
  // the cap would fail everyone's pushes); what does not fit runs next minute.
  const plan = planCron(
    results.map((row) => ({ ...row, mac: fromRow(row) })),
    now,
    deps.budget ?? CRON_BUDGET,
    expired.map((row) => ({ ...row, mac: liveMac(row) })),
  );
  const restarts = plan.filter((s) => s.kind === "restart");
  await Promise.allSettled([
    restarts.length && restart(deps, restarts, now),
    ...plan.filter((s) => s.kind !== "restart").map(async ({ row, mac, push }) => {
      const res = await db
        .prepare(
          `UPDATE push_macs SET online = ?3, snapshot = ?4, idle_since = ?5, last_push_at = ?6, rev = rev + 1
           WHERE email = ?1 AND mac_id = ?2 AND rev = ?7`,
        )
        .bind(row.email, row.mac_id, mac.online ? 1 : 0, JSON.stringify(mac.sessions), mac.idle_since, mac.last_push_at, row.rev)
        .run();
      if (!res.meta.changes) return; // the Mac posted meanwhile; its post decides
      await dispatch(deps, row.email, row.mac_id, cleanMacName(row.mac_name), mac, push, now);
    }),
  ]);
}

/**
 * Restart steps: end every handled old card now (it is still live, and a new card
 * must never sit beside it), push-to-start the phones due one; every handled expired
 * row goes in the one drop batch, so a dead old token needs nothing more.
 */
async function restart(deps, steps, now) {
  const pushes = [];
  for (const { start, row: e } of steps) {
    const old = { email: e.email, device_id: e.device_id, kind: "la_expired", activity_id: e.activity_id, token: e.token, env: e.env };
    // An expired sign-in's card ends as logout's do (endCards): no session list (#1014).
    const cs = e.signed_out ? contentState([], false) : contentState(e.mac?.sessions ?? [], e.mac?.online ?? false);
    pushes.push(laPush(old, 5, laPayload("end", cs, now, { "dismissal-date": now })));
    if (!start) continue;
    const row = { email: e.email, device_id: e.device_id, kind: "la_start", activity_id: "", token: e.start_token, env: e.start_env };
    pushes.push(startPush(row, e.mac_id, e.mac_name, e.mac.sessions, now));
  }
  const handled = steps.map(({ row: e }) => ({ ...e, kind: "la_expired" }));
  await deliver(deps, pushes, handled, (sent) => startedStatements(deps.db, pushes, sent, now));
}

/**
 * #2775: one channel alert (payload from channelLogic.channelAlertPayload: a kind and a message id,
 * never content) to every live `alert` token of the account, as dispatch's alert loop; dead tokens
 * are dropped through deliver. -> the APNs results.
 */
export async function channelAlert(deps, email, payload, collapse, priority = 10, expiration = undefined) {
  const rows = await tokens(deps.db, deps.now(), `+kind = 'alert'`, email);
  if (!rows.length) return [];
  return deliver(deps, rows.map((row) => ({ row, pushType: "alert", priority, payload, collapseId: collapse, expiration })));
}

/** deleteDevice: end every card showing the Mac (#573), then one batch: extra + the purge. */
export const purgeMac = (deps, email, macId, extra = []) =>
  endCards(deps, `email = ?1 AND +kind = 'la_update' AND mac_id = ?2`, [email, macId], () => [
    ...extra,
    ...purgeMacStatements(deps.db, email, macId),
  ]);

/** deleteAccount: end every card of the account (#573), then one batch: extra + the purge. */
export const purgeAccount = (deps, email, extra = []) =>
  endCards(deps, `email = ?1`, [email], () => [...extra, ...purgeAccountStatements(deps.db, email)]);

/** POST /auth/logout: end every card the session registered (#573), then delete the session and its tokens. */
export const logout = async (deps, tokenHash) => {
  // #2775: the enabled Macs this Bearer enrolled, read first: their pending sends get a relay receipt.
  const { results: macs } = await deps.db
    .prepare(`SELECT email, mac_id FROM channel_macs WHERE mac_token_hash = ?1 AND enabled = 1`)
    .bind(tokenHash)
    .all();
  const now = deps.now();
  await endCards(deps, `token_hash = ?1`, [tokenHash], () => logoutStatements(deps.db, tokenHash, now));
  for (const m of macs) await signedOutAlert(deps, m.email, m.mac_id, now);
};

/**
 * #2775: the statements that answer a Mac's pending down rows when it signs out (logout of its enrolled
 * Bearer, or enroll enabled:false): one relay receipt {status: not_delivered, reason: mac_signed_out}
 * per pending row (client_id signout-<down id>, so a repeat makes none), then the cursor jumps to the
 * head so no pull serves them later. where(alias) selects the channel_macs rows; binds fill it from ?1;
 * now is the next parameter. Both run only while the row is still enabled, so they go before the
 * disable or the delete in the same batch.
 */
export function signedOutStatements(db, where, binds, now) {
  const n = `?${binds.length + 1}`;
  return [
    db
      .prepare(
        `INSERT INTO channel_messages (email, mac_id, dir, seq, id, kind, client_id, body_json, relay_sig, created_at, purge_at)
         SELECT d.email, d.mac_id, 'up',
           MAX(COALESCE((SELECT MAX(u.seq) FROM channel_messages u WHERE u.email = d.email AND u.mac_id = d.mac_id
             AND u.dir = 'up'), 0), c.up_seq) + ROW_NUMBER() OVER (PARTITION BY d.email, d.mac_id ORDER BY d.seq),
           'm_' || lower(hex(randomblob(16))), 'receipt', 'signout-' || d.id,
           json_object('origin_ts', ${n}, 'for', d.id, 'status', 'not_delivered', 'reason', 'mac_signed_out'),
           NULL, ${n}, ${n} + ${7 * 86400}
         FROM channel_macs c JOIN channel_messages d ON d.email = c.email AND d.mac_id = c.mac_id AND d.dir = 'down'
         WHERE ${where("c")} AND c.enabled = 1 AND d.seq > c.pull_cursor AND d.purge_at > ${n}
         ON CONFLICT(email, mac_id, dir, client_id) DO NOTHING`,
      )
      .bind(...binds, now),
    db
      .prepare(
        `UPDATE channel_macs SET pull_cursor = MAX(pull_cursor, COALESCE((SELECT MAX(m.seq) FROM channel_messages m
           WHERE m.email = channel_macs.email AND m.mac_id = channel_macs.mac_id AND m.dir = 'down'), 0))
         WHERE ${where("channel_macs")} AND enabled = 1`,
      )
      .bind(...binds),
  ];
}

/** #2775: one alert for the mac_signed_out receipts just made (the newest one's id); never throws. */
export async function signedOutAlert(deps, email, macId, now) {
  try {
    const row = await deps.db
      .prepare(
        `SELECT m.id, (SELECT name FROM devices d WHERE d.email = ?1 AND d.device_id = ?2) AS name FROM channel_messages m
         WHERE m.email = ?1 AND m.mac_id = ?2 AND m.dir = 'up' AND m.created_at = ?3 AND m.client_id LIKE 'signout-%'
         ORDER BY m.seq DESC LIMIT 1`,
      )
      .bind(email, macId, now)
      .first();
    if (!row) return;
    const text = alertText("receipt", { status: "not_delivered" });
    await channelAlert(deps, email, channelAlertPayload(macId, cleanMacName(row.name), row.id, text), await collapseId(macId, row.id));
  } catch (e) {
    console.warn(`channel: signed-out alert failed: ${e}`);
  }
}

/** #2775: record a Mac's sign-in Bearer (/activate, /channel/enroll): it never sends a down message. */
export function macTokenStatement(db, tokenHash, email, now) {
  return db
    .prepare(`INSERT INTO channel_mac_tokens (token_hash, email, created_at) VALUES (?1, ?2, ?3) ON CONFLICT(token_hash) DO NOTHING`)
    .bind(tokenHash, email, now);
}

/** deleteDevice: the Mac's status row, every card showing it, and its channel rows (#2775). */
export function purgeMacStatements(db, email, macId) {
  return [
    db.prepare(`DELETE FROM push_macs WHERE email = ?1 AND mac_id = ?2`).bind(email, macId),
    db.prepare(`DELETE FROM push_tokens WHERE email = ?1 AND +kind = 'la_update' AND mac_id = ?2`).bind(email, macId),
    db.prepare(`DELETE FROM channel_messages WHERE email = ?1 AND mac_id = ?2`).bind(email, macId),
    db.prepare(`DELETE FROM channel_macs WHERE email = ?1 AND mac_id = ?2`).bind(email, macId),
  ];
}

/** deleteAccount: every push row and every channel row (#2775) of the account. */
export function purgeAccountStatements(db, email) {
  return [
    db.prepare(`DELETE FROM push_macs WHERE email = ?1`).bind(email),
    db.prepare(`DELETE FROM push_tokens WHERE email = ?1`).bind(email),
    db.prepare(`DELETE FROM channel_messages WHERE email = ?1`).bind(email),
    db.prepare(`DELETE FROM channel_macs WHERE email = ?1`).bind(email),
    db.prepare(`DELETE FROM channel_mac_tokens WHERE email = ?1`).bind(email),
  ];
}

/**
 * POST /auth/logout: the session, every push token it registered, and the channel enrolment it
 * made (#2775: a signed-out Mac answers 409 mac_not_enrolled to new sends even if its disable
 * post never landed).
 */
export function logoutStatements(db, tokenHash, now = Math.floor(Date.now() / 1000)) {
  return [
    db.prepare(`DELETE FROM sessions WHERE token_hash = ?1`).bind(tokenHash),
    db.prepare(`DELETE FROM push_tokens WHERE token_hash = ?1`).bind(tokenHash),
    ...signedOutStatements(db, (t) => `${t}.mac_token_hash = ?1`, [tokenHash], now),
    db.prepare(`DELETE FROM channel_macs WHERE mac_token_hash = ?1`).bind(tokenHash),
    db.prepare(`DELETE FROM channel_mac_tokens WHERE token_hash = ?1`).bind(tokenHash),
  ];
}

/**
 * The daily cleanup: expired sessions, then push tokens whose session is gone. An expired
 * session that a card row (la_update, la_expired) still points at stays until the next night
 * (#1014): the minute cron ends that card over APNs first, and only finds it through the
 * session's expires_at (EXPIRED), since a card row with no sessions row reads as live.
 * Readers of sessions all check expires_at themselves (requireSession, EXPIRED/LIVE).
 */
export function sessionCleanupStatements(db, now) {
  return [
    db
      .prepare(
        `DELETE FROM sessions WHERE expires_at IS NOT NULL AND expires_at < ?1 AND NOT EXISTS (SELECT 1 FROM push_tokens t
           WHERE t.token_hash = sessions.token_hash AND t.kind IN ('la_update', 'la_expired'))`,
      )
      .bind(now),
    db.prepare(
      `DELETE FROM push_tokens WHERE NOT EXISTS (SELECT 1 FROM sessions s WHERE s.token_hash = push_tokens.token_hash)`,
    ),
    // #1939: an la_ended token past iOS's 8 h limit can name no live card any more.
    db.prepare(`DELETE FROM push_tokens WHERE kind = 'la_ended' AND created_at <= ?1`).bind(now - LA_MAX_AGE_S),
  ];
}
