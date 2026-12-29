// Pure live-status rules (#521): body validation, the Live Activity content-state,
// edge detection, the cron's lapse/end/re-push decision, APNs payloads, the APNs
// response classification and the ES256 provider JWT. Plain .mjs (like wakeId.mjs)
// so `node --test` imports it raw. The D1 side lives in pushStore.mjs.

export const MAX_SESSIONS = 20; // per POST /push/sessions
export const CARD_SESSIONS = 6; // shown on the card, the rest is `more`
export const CUT = 40; // name/alias characters inside the content-state
export const ALERT_LIMIT_S = 120; // one "needs you" alert per session per 120 s
export const LAPSE_S = 180; // no heartbeat for this long = offline
export const IDLE_END_S = 600; // nothing working/blocked this long ends the card
// #766: the re-push only moves the stale-date, and the Worker ends a card itself (lapse,
// idle end), so the stale-date is a backstop for a dead cron: 1 phone wake an hour, not 6.
export const REPUSH_S = 3000; // re-push a live card whose last push is older
export const STALE_S = 3600; // stale-date = now + 1 h
export const OFFLINE_DISMISS_S = 600; // an offline card stays 10 min, then goes
export const START_GAP_S = 60; // no second push-to-start while the first is landing
export const RATE_PER_MIN = 60; // POST /push/sessions per Mac per minute
export const LA_MAX_AGE_S = 8 * 3600; // iOS ends any Live Activity after 8 h
// The cron rotates a card this long before iOS's limit (#546): it ends the old one and
// push-starts a new one while the old is still live, so no frozen card stays beside it.
export const ROTATE_LEAD_S = 600;
export const MAX_PHONES = 10; // install ids per account; an 11th evicts the least recently updated
// Free plan: 50 subrequests per invocation, APNs fetches and D1 queries together.
// The cron spends 2 up front (the 8 h purge batch, the SELECT), so 44 leaves 4 of margin.
export const CRON_BUDGET = 44; // subrequests per cron run for the steps
export const STEP_D1 = 3; // D1 queries per cron step: the guarded UPDATE, the card SELECT, one drop batch
export const SEQ_AHEAD_MS = 3600 * 1000; // a seq more than 1 h past the Worker's clock is a 400
export const MAX_BODY = 32768; // bytes; a larger push route body is a 413
export const ATTRIBUTES_TYPE = "ProsperSessionsAttributes";
// #770: a phone in Battery saver ("saver") gets at most one paced card update per 120 s; the
// minute cron flushes a deferred one, so a change lands 120-180 s late. Blocked edges (in or out), starts,
// ends and the cron's re-push are never paced. "live" (and anything else) is the #766 timing.
export const MODES = ["live", "saver"];
export const SAVER_GAP_S = 120;
// QA #600 INFO-2: a card update or idle end APNs failed (error, not a dead token) is tried
// again on the next cron, at most this many sends in a row, so a dead token is not hammered.
export const SEND_TRIES = 3;

const RANK = { blocked: 0, working: 1, done: 2, idle: 3 }; // Agent Island urgency
const byUrgency = (a, b) => RANK[a.state] - RANK[b.state] || (a.name < b.name ? -1 : a.name > b.name ? 1 : 0);
const KINDS = ["alert", "la_start", "la_update"];
const ENVS = ["production", "sandbox"];
const PHONE_ID_RE = /^[A-Za-z0-9-]{8,64}$/; // phone install id (a UUID is 36)
const ID_RE = /^[A-Za-z0-9._:-]{1,128}$/; // mac_id (64 hex today), activity_id
const TOKEN_RE = /^[0-9A-Fa-f]{16,512}$/;
// Controls (Cc: C0, DEL, C1), format characters (Cf: the bidi marks, embeddings,
// overrides and isolates, U+061C, zero-width and invisible operators, the soft hyphen,
// the BOM, the Arabic number signs, interlinear annotations, U+E0001) and the
// line/paragraph separators (Zl, Zp). Mirrors the Mac's AgentPrompt.isHidden. Two Cf
// exceptions, which build emoji and cannot reorder text: U+200D ZWJ (emoji sequences)
// and the tags U+E0020..U+E007F (subdivision flags: U+1F3F4, tags, U+E007F).
// None of the rest belongs in a name; the bidi ones can reorder the lock-screen text.
const CTRL_RE = /(?![\u200d\u{e0020}-\u{e007f}])[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u;
const CTRL_ALL = new RegExp(CTRL_RE.source, "gu");
// Printable, well-formed text: a lone surrogate would re-escape to 6 bytes in the
// payload and break the 4 KB budget; a control character has no business in a name.
const isText = (s, max, min = 0) =>
  typeof s === "string" && s.isWellFormed() && !CTRL_RE.test(s) && [...s].length >= min && [...s].length <= max;

const absent = (v) => v === undefined || v === null;
const isId = (v, re = ID_RE) => typeof v === "string" && re.test(v);
const isObj = (v) => !!v && typeof v === "object" && !Array.isArray(v);
const bad = (error) => ({ error });

/** POST /push/tokens body -> {value} or {error}. */
export function parseTokenBody(b) {
  if (!isObj(b)) return bad("invalid_body");
  if (!isId(b.device_id, PHONE_ID_RE)) return bad("invalid_device_id");
  if (!KINDS.includes(b.kind)) return bad("invalid_kind");
  if (!isId(b.token, TOKEN_RE)) return bad("invalid_token");
  if (!ENVS.includes(b.env)) return bad("invalid_env");
  if (b.kind === "la_update") {
    if (!isId(b.activity_id)) return bad("invalid_activity_id");
    if (!isId(b.mac_id)) return bad("invalid_mac_id");
  } else if (!absent(b.activity_id) || !absent(b.mac_id)) {
    return bad("unexpected_field"); // only la_update carries an activity/mac
  }
  return {
    value: {
      device_id: b.device_id,
      kind: b.kind,
      token: b.token,
      env: b.env,
      activity_id: b.kind === "la_update" ? b.activity_id : "",
      mac_id: b.kind === "la_update" ? b.mac_id : null,
      mode: MODES.includes(b.mode) ? b.mode : "live", // missing or unknown: live (an old phone)
    },
  };
}

/** DELETE /push/tokens body -> {value} or {error}. */
export function parseDeleteBody(b) {
  if (!isObj(b)) return bad("invalid_body");
  if (!isId(b.device_id, PHONE_ID_RE)) return bad("invalid_device_id");
  if (!absent(b.kind) && !KINDS.includes(b.kind)) return bad("invalid_kind");
  if (!absent(b.activity_id) && !isId(b.activity_id)) return bad("invalid_activity_id");
  if (!absent(b.activity_id) && !absent(b.kind) && b.kind !== "la_update") return bad("unexpected_field");
  return { value: { device_id: b.device_id, kind: b.kind ?? null, activity_id: b.activity_id ?? null } };
}

function parseSession(s) {
  if (!isObj(s)) return null;
  const { name, alias, state, agents } = s;
  if (!isText(name, 64, 1)) return null;
  if (!absent(alias) && !isText(alias, 64)) return null;
  if (typeof state !== "string" || !Object.hasOwn(RANK, state)) return null;
  if (!absent(agents) && !(Number.isSafeInteger(agents) && agents >= 0 && agents <= 999)) return null;
  const out = { name, state };
  if (alias) out.alias = alias;
  if (!absent(agents)) out.agents = agents;
  return out;
}

/**
 * POST /push/sessions body -> {value: {mac_id, seq, offline, sessions|null}} or {error}.
 * nowS = the Worker's clock (unix seconds): a seq over an hour ahead of it would lock
 * the Mac out until its devices row is deleted, so it is a 400.
 */
export function parseSessionsBody(b, nowS) {
  if (!isObj(b)) return bad("invalid_body");
  if (!isId(b.mac_id)) return bad("invalid_mac_id");
  if (!Number.isSafeInteger(b.seq) || b.seq <= 0 || !(b.seq <= nowS * 1000 + SEQ_AHEAD_MS)) return bad("invalid_seq");
  if (!absent(b.offline) && typeof b.offline !== "boolean") return bad("invalid_offline");
  if (!absent(b.sessions) && !Array.isArray(b.sessions)) return bad("invalid_sessions");
  if (b.offline === true && !absent(b.sessions)) return bad("offline_with_sessions");
  let sessions = null;
  if (Array.isArray(b.sessions)) {
    if (b.sessions.length > MAX_SESSIONS) return bad("too_many_sessions");
    sessions = [];
    const seen = new Set();
    for (const raw of b.sessions) {
      const s = parseSession(raw);
      if (!s) return bad("invalid_session");
      if (seen.has(s.name)) return bad("duplicate_session");
      seen.add(s.name);
      sessions.push(s);
    }
  }
  return { value: { mac_id: b.mac_id, seq: b.seq, offline: b.offline === true, sessions } };
}

/** The Mac's devices.name for a payload: the CTRL class stripped, not rejected; cut to 64. */
export function cleanMacName(raw) {
  return cut(String(raw || "").toWellFormed().replace(CTRL_ALL, ""), 64) || "Mac";
}

/**
 * The body of a push route, capped before JSON parse. req = a fetch Request (or
 * {headers, body}). -> {tooLarge: true} | {value} (null when not JSON). A body
 * without content-length (chunked) is counted as it streams and cancelled past the
 * cap, so at most MAX_BODY plus one chunk is ever held.
 */
export async function readBody(req) {
  if (Number(req.headers.get("content-length")) > MAX_BODY) return { tooLarge: true };
  const chunks = [];
  let size = 0;
  const reader = req.body?.getReader();
  for (let r; reader && !(r = await reader.read()).done; ) {
    size += r.value.byteLength;
    if (size > MAX_BODY) {
      reader.cancel().catch(() => {});
      return { tooLarge: true };
    }
    chunks.push(r.value);
  }
  try {
    return { value: JSON.parse(await new Blob(chunks).text()) };
  } catch {
    return { value: null };
  }
}

/** PUSH_CRON_BUDGET -> subrequests per cron run: unset or junk is the default; any
 *  number is clamped to [MAX_PHONES + STEP_D1, 48], so the largest step always fits
 *  and a run stays under the free plan's 50 with the 2 up front. */
export function cronBudget(raw) {
  const n = parseInt(raw ?? "", 10);
  return Number.isFinite(n) ? Math.min(48, Math.max(MAX_PHONES + STEP_D1, n)) : CRON_BUDGET;
}

/** First `n` code points (never splits a surrogate pair). */
export function cut(s, n = CUT) {
  const cps = [...s];
  return cps.length > n ? cps.slice(0, n).join("") : s;
}

const blockedSet = (sessions) => JSON.stringify(sessions.filter((s) => s.state === "blocked").map((s) => s.name).sort());

export const isActive = (sessions) => sessions.some((s) => s.state === "working" || s.state === "blocked");

/** A Mac that should be showing a card: online, not lapsed, something working or blocked. */
export const wantsCard = (mac, now) => mac.online && now - mac.last_seen < LAPSE_S && isActive(mac.sessions);

/**
 * A card the cron rotated ahead of iOS's 8 h limit (#546): p = {mac (null when gone), start_token (the
 * phone's la_start, or null), has_card (the phone holds a newer card for this Mac)}.
 * -> "start" (push-to-start the phone again), "drop" (nothing to restart) or "wait"
 * (a push-to-start for this Mac is under START_GAP_S old and may be this phone's card
 * landing: ask again next minute, when has_card tells).
 */
export function restartStep(p, now) {
  if (!p.mac || !p.start_token || p.has_card || !wantsCard(p.mac, now)) return "drop";
  if (p.mac.started_at !== null && now - p.mac.started_at < START_GAP_S) return "wait";
  return "start";
}

/** The Live Activity content-state the phone decodes (contract v1). No timestamps. */
export function contentState(sessions, online = true) {
  const counts = { blocked: 0, working: 0, idle: 0, done: 0 };
  for (const s of sessions) counts[s.state]++;
  const top = [...sessions]
    .sort(byUrgency)
    .slice(0, CARD_SESSIONS)
    .map((s) => {
      const o = { name: cut(s.name) };
      if (s.alias) o.alias = cut(s.alias);
      o.state = s.state;
      if (s.agents !== undefined) o.agents = s.agents;
      return o;
    });
  return { v: 1, online, counts, sessions: top, more: sessions.length - top.length };
}

export const emptyMac = () => ({
  seq: 0,
  last_seen: 0,
  online: false,
  sessions: [],
  last_push_at: null,
  last_alert: {},
  idle_since: null,
  started_at: null,
  blocked: [],
});

// #766: the card's content without the subagent counts, which move constantly in a busy
// session. A count change alone wakes no phone; the next push (a real change, a re-push,
// a start) carries the latest count, since contentState always includes it.
const shown = (sessions) => JSON.stringify(contentState(sessions.map(({ agents, ...s }) => s)));

const noPush = () => ({ start: false, update: false, priority: 5, end: null, alerts: [] });

/**
 * Apply one validated POST /push/sessions to the stored Mac state. Returns null for
 * a stale seq (at or below the stored one; postSessions answers it 409 stale_seq, #1074),
 * else {mac, push}: the next state and
 * what to send. push.end = {dismissal} ends every card of the Mac; push.start asks
 * for push-to-start where a phone has no card; push.alerts are "needs you" alerts.
 */
export function reduceSessions(prev, input, now) {
  if (prev && input.seq <= prev.seq) return null;
  const base = prev ?? emptyMac();
  const mac = { ...base, seq: input.seq, last_seen: now };
  const push = noPush();

  if (input.offline) {
    Object.assign(mac, { online: false, sessions: [], idle_since: null });
    push.end = { dismissal: now + OFFLINE_DISMISS_S, retry: true, keep: true };
    return { mac, push };
  }
  if (!input.sessions) {
    // Heartbeat: liveness only. After a lapse the snapshot is empty until the next
    // sessions post (absent, never stale).
    mac.online = true;
    if (!base.online) mac.idle_since = now; // a Mac that is not online holds no sessions
    return { mac, push };
  }

  const before = base.online ? base.sessions : [];
  const after = input.sessions;
  const prevState = new Map(before.map((s) => [s.name, s.state]));
  const entered = after.filter((s) => s.state === "blocked" && prevState.get(s.name) !== "blocked");
  // The alert edge compares with the last sessions post, not with the card: a session
  // blocked before a lapse or an offline and still blocked on return was never seen
  // out of blocked, so it does not alert again (the push-to-start still goes).
  const wasBlocked = new Set(base.blocked);
  // In the card's order, so the first one names an aggregate alert (see alertPayload).
  const alertable = after.filter((s) => s.state === "blocked" && !wasBlocked.has(s.name)).sort(byUrgency);

  const lastAlert = {};
  for (const [name, t] of Object.entries(base.last_alert)) if (now - t < ALERT_LIMIT_S) lastAlert[name] = t;
  for (const s of alertable) {
    if (lastAlert[s.name] !== undefined) continue; // alerted under 120 s ago
    lastAlert[s.name] = now;
    push.alerts.push({ name: s.name, label: s.alias || s.name });
  }

  const startEdge = (isActive(after) && !isActive(before)) || entered.length > 0;
  push.start = startEdge && !(base.started_at !== null && now - base.started_at < START_GAP_S);
  push.update = !base.online || shown(before) !== shown(after);
  push.priority = entered.length > 0 ? 10 : 5;
  // #770: a saver card may defer it, but not a blocked edge in either direction: a card must
  // not say "needs you" for minutes after the prompt was answered (the Mac posts both at once).
  // Leaving blocked stays priority 5; only entering it is urgent.
  push.paced = blockedSet(before) === blockedSet(after);

  mac.online = true;
  mac.sessions = after;
  mac.last_alert = lastAlert;
  mac.blocked = after.filter((s) => s.state === "blocked").map((s) => s.name);
  mac.idle_since = isActive(after) ? null : base.online && base.idle_since !== null ? base.idle_since : now;
  if (push.start) mac.started_at = now;
  if (push.start || push.update) mac.last_push_at = now;
  return { mac, push };
}

/**
 * The every-minute cron for one online Mac. hasCard = some phone holds a la_update
 * token for it; due = how many of those have an update due (a saver deferral, a failed
 * send's retry). Returns null (nothing to do) or {kind, mac, push}:
 *  lapse  - no heartbeat for 180 s: offline, cards end with online:false, dismissal +600
 *           (a failed end keeps its card, failures counted, and the offline post's too);
 *  reend  - an offline Mac's failed ends (pending cards), tried again, at most SEND_TRIES in a row;
 *  end    - nothing working/blocked for 10 min: cards end now (a failed end stays, retried);
 *  repush - last push over 50 min ago: same state again so the stale-date moves;
 *  flush  - only the due cards get the current state.
 */
export function cronStep(mac, hasCard, now, due = 0, pending = 0) {
  const push = noPush();
  if (!mac.online) {
    // An offline Mac whose end failed (cards kept at 0 < fails < SEND_TRIES): end them again.
    if (!pending) return null;
    push.end = { dismissal: now + OFFLINE_DISMISS_S, retry: true, keep: true, again: true };
    return { kind: "reend", mac, push };
  }
  if (now - mac.last_seen >= LAPSE_S) {
    push.end = { dismissal: now + OFFLINE_DISMISS_S, retry: true, keep: true };
    return { kind: "lapse", mac: { ...mac, online: false, sessions: [], idle_since: null }, push };
  }
  if (!hasCard) return null;
  if (mac.idle_since !== null && now - mac.idle_since >= IDLE_END_S) {
    push.end = { dismissal: now, retry: true };
    return { kind: "end", mac: { ...mac, last_push_at: now }, push };
  }
  if (now - (mac.last_push_at ?? 0) >= REPUSH_S) {
    push.update = true;
    return { kind: "repush", mac: { ...mac, last_push_at: now }, push };
  }
  if (due > 0) {
    push.update = true;
    push.flush = true;
    return { kind: "flush", mac, push };
  }
  return null;
}

/**
 * #770: does this la_update row get an update now? A live card always; a saver card when
 * the update is not paced (blocked edge, cron step), on its first push, or 120 s after its
 * last one. Otherwise it is deferred to due_at = last push + 120 s, which the cron flushes.
 * row = {mode, pushed_at}.
 */
export const sendNow = (row, push, now) =>
  row.mode !== "saver" || !push.paced || row.pushed_at === null || now - row.pushed_at >= SAVER_GAP_S;

const KIND_ORDER = { lapse: 0, reend: 1, end: 2, restart: 3, flush: 4, repush: 5 };
const dueAt = ({ kind, row }) =>
  kind === "restart"
    ? row.created_at
    : kind === "lapse" || kind === "reend"
      ? row.mac.last_seen
      : kind === "end"
        ? row.mac.idle_since
        : (row.mac.last_push_at ?? 0); // repush, flush

/**
 * One cron run over every online Mac: rows = [{mac, cards, due, ...}] where cards = the
 * phones holding a card for it, due = those with an update due. A step costs its APNs
 * sends (cards; a flush, due) plus STEP_D1 queries. Lapses go first, then ends, then
 * flushes (#770), then re-pushes (the failed-end retries of offline Macs share this budget), each oldest due first; a step
 * that no longer fits the budget waits for the next minute (its row is untouched, so
 * it is due again). -> [{kind, mac, push, row}] in send order.
 *
 * expired = the cards the 8 h purge took (see restartStep), oldest first after the
 * lapses and ends, before the re-pushes: {kind: "restart", start, row}. A restart costs
 * an end to the old card, a start when it starts, and all of a run's restarts share
 * one delete batch; one that does not fit keeps its row and runs next minute.
 */
export function planCron(rows, now, budget = CRON_BUDGET, expired = []) {
  const steps = [];
  for (const row of rows) {
    const r = cronStep(row.mac, row.cards > 0, now, row.due ?? 0, row.pending ?? 0);
    if (r) steps.push({ ...r, row });
  }
  for (const row of expired) {
    const act = restartStep(row, now);
    if (act !== "wait") steps.push({ kind: "restart", start: act === "start", row });
  }
  steps.sort((a, b) => KIND_ORDER[a.kind] - KIND_ORDER[b.kind] || dueAt(a) - dueAt(b));
  const out = [];
  let left = budget;
  let batch = 0; // the restarts' shared delete batch, paid by the first one taken
  for (const s of steps) {
    const cost =
      s.kind === "restart" ? (s.start ? 2 : 1) + (batch ? 0 : 1) : (s.kind === "flush" ? s.row.due : s.kind === "reend" ? s.row.pending : s.row.cards) + STEP_D1;
    if (cost > left) continue;
    left -= cost;
    if (s.kind === "restart") batch = 1;
    out.push(s);
  }
  return out;
}

/** A Live Activity payload: every one carries aps.timestamp and stale-date. */
export function laPayload(event, cs, now, extra = {}) {
  return { aps: { timestamp: now, event, "content-state": cs, "stale-date": now + STALE_S, ...extra } };
}

export function startPayload(cs, now, macId, macName) {
  return laPayload("start", cs, now, {
    "attributes-type": ATTRIBUTES_TYPE,
    attributes: { mac_id: macId, mac_name: macName },
    alert: { title: macName, body: "Agents are working" }, // iOS requires one; no sound
  });
}

/**
 * The "needs you" alert. A post sends at most one per phone: alerts = every session
 * alertable in it, in card order. Two or more read "<first> and N more need you".
 * userInfo: {mac_id, session: the first name, more: the others' count, 0 for one}. The
 * phone opens that session only when more is 0, the Mac's list otherwise.
 */
export function alertPayload(macId, macName, alerts) {
  const [alert] = alerts;
  const body = alerts.length > 1 ? `${alert.label} and ${alerts.length - 1} more need you` : `${alert.label} needs you`;
  return {
    aps: { alert: { title: macName, body }, sound: "default", "thread-id": macId },
    mac_id: macId,
    session: alert.name,
    more: alerts.length - 1,
  };
}

/**
 * apns-collapse-id (32 hex, under the 64-byte cap): a hash of mac_id + session name for
 * one session; of mac_id alone for an aggregate, so a later aggregate replaces it.
 */
export async function collapseId(macId, name) {
  const key = name === undefined ? macId : `${macId}\n${name}`;
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(key));
  return [...new Uint8Array(d)].map((b) => b.toString(16).padStart(2, "0")).join("").slice(0, 32);
}

/** ok | drop (delete the token) | auth (provider JWT rejected) | error. */
export function classifyApns(status, reason) {
  if (status === 200) return "ok";
  if (status === 410) return "drop";
  if (status === 400 && (reason === "BadDeviceToken" || reason === "DeviceTokenNotForTopic")) return "drop";
  if (status === 403 && (reason === "ExpiredProviderToken" || reason === "InvalidProviderToken")) return "auth";
  return "error";
}

export const apnsHost = (env) => (env === "sandbox" ? "api.sandbox.push.apple.com" : "api.push.apple.com");

/**
 * Send one push through `fetchFn` (the only way out to APNs; tests inject it).
 * p = {row: {token, env}, pushType: "alert"|"liveactivity", priority, payload, collapseId?, expiration?}.
 * expiration (unix seconds): Apple gives up on a phone it has not reached by then; without one, its default.
 * The fetch is bounded (QA #431 L1): a stalled APNs is "error", so a request path that
 * ends cards before its delete still deletes inside the iOS client's 10 s.
 */
export const APNS_TIMEOUT_MS = 5000;
export async function sendApns(fetchFn, { jwt, topic, timeoutMs = APNS_TIMEOUT_MS, log }, p) {
  const headers = {
    authorization: `bearer ${jwt}`,
    "apns-topic": p.pushType === "liveactivity" ? `${topic}.push-type.liveactivity` : topic,
    "apns-push-type": p.pushType,
    "apns-priority": String(p.priority),
    "content-type": "application/json",
  };
  if (p.collapseId) headers["apns-collapse-id"] = p.collapseId;
  if (p.expiration) headers["apns-expiration"] = String(p.expiration);
  let res;
  try {
    res = await fetchFn(`https://${apnsHost(p.row.env)}/3/device/${p.row.token}`, {
      method: "POST",
      headers,
      body: JSON.stringify(p.payload),
      signal: AbortSignal.timeout(timeoutMs),
    });
  } catch {
    await logLiveActivity(log, p, "none", "", "error");
    return "error";
  }
  const reason =
    res.status === 200
      ? ""
      : await res
          .json()
          .then((j) => (typeof j?.reason === "string" ? j.reason : ""))
          .catch(() => "");
  const r = classifyApns(res.status, reason);
  await logLiveActivity(log, p, res.status, reason, r);
  return r;
}

// One line per liveactivity push (OQ-168 probe): status, APNs reason, classify result and the
// first 8 hex of SHA-256(token) to follow one card. Never the token, JWT or payload.
async function logLiveActivity(log, p, status, reason, result) {
  if (!log || p.pushType !== "liveactivity") return;
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(p.row.token));
  const id = [...new Uint8Array(d).slice(0, 4)].map((b) => b.toString(16).padStart(2, "0")).join("");
  log(`apns: liveactivity status=${status} reason=${reason || "-"} result=${result} token=${id}`);
}

const b64url = (bytes) => {
  let s = "";
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
};

/** Import the .p8 (PKCS#8 PEM, P-256) APNs auth key for signing. */
export function importP8(pem) {
  const der = Uint8Array.from(atob(pem.replace(/-----[^-]+-----/g, "").replace(/\s+/g, "")), (c) =>
    c.charCodeAt(0),
  );
  return crypto.subtle.importKey("pkcs8", der, { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
}

/** APNs provider token: ES256 JWT, header {alg, kid}, claims {iss: team, iat}. */
export async function signApnsJwt(key, keyId, teamId, iat) {
  const enc = (o) => b64url(new TextEncoder().encode(JSON.stringify(o)));
  const input = `${enc({ alg: "ES256", kid: keyId })}.${enc({ iss: teamId, iat })}`;
  // WebCrypto ECDSA returns raw r||s (IEEE P1363), which is exactly the JWS form.
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, new TextEncoder().encode(input));
  return `${input}.${b64url(new Uint8Array(sig))}`;
}
