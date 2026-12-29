// Pure rules of the Prosper Remote emergency channel (#2775, design #2774 sections 2.1, 4, 5): body
// validation, the canonical relay string, the trust decisions over one gate row, kind rules and the
// generic alert payload. Plain .mjs so `node --test` runs it raw; the D1 side is channelStore.mjs.
//
// Operator rulings 2026-12-22 (design section 12): sign-in only (no phone key, no origin_sig, no
// channel_keys) and never expire (no expires_at, no expired state or receipt; the 7-day purge stays).

export const PROTOCOL_V = 1;
export const MAX_TEXT_BYTES = 8000; // send text and reply text, UTF-8 bytes
export const MAX_BODY_JSON = 24000; // body_json characters; the route body is capped at 32 KB before the parse
export const MAX_SESSION_NAME = 128;
export const MAX_DETAIL = 500;
export const MAX_SESSION_ROWS = 50; // a sessions post or a receipt's list
export const MAX_LINES = 200; // a prompt's context / options / lines
export const PURGE_S = 7 * 86400; // every kind: created_at + 7 days
export const PULL_MAX = 20;
export const FEED_MAX = 100;
export const FEED_DEFAULT = 50;
// Rate limits, as wake.ts (KV counter, TTL refreshed on each hit).
export const SEND_LIMIT = 30; // down messages per mac per 15 min (wake.ts:55-58)
export const SEND_WINDOW_S = 900;
export const POST_LIMIT = 120; // up posts per mac per minute
export const POST_WINDOW_S = 60;
// Sign-in pushes per mac per rolling hour, counted in D1: the Mac's own limit is 6 an hour, so an
// honest Mac stays below this one even when its posts arrive bunched.
export const SIGNIN_LIMIT = 8;
export const SIGNIN_WINDOW_S = 3600;
export const SIGNIN_TTL_S = 1800; // a request is over after 30 minutes: a phone reached later must not ring
export const WAKE_LIMIT = 30; // the rl:wake:<id> budget POST /wake/:id spends (wake.ts:55-58)
export const WAKE_TTL_S = 604800; // wake.ts SET_TTL

export const DOWN_KINDS = ["send", "list_request"];
export const UP_KINDS = ["receipt", "reply", "prompt", "sessions", "signin"];
export const RECEIPT_STATUSES = ["delivered", "delivered_unconfirmed", "not_delivered", "no_such_session"];
export const VIAS = ["say", "wait", "set_default"];

export const MAC_ID_RE = /^[A-Za-z0-9_-]{1,128}$/;
export const CLIENT_ID_RE = /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/;
export const MESSAGE_ID_RE = /^m_[0-9a-f]{32}$/;
export const SIGNIN_ID_RE = /^si-[a-z0-9]{26}$/; // the Mac's sign-in request: 128 random bits in base32
const WAKE_ID_SHAPE = /^[\w.\-:]{1,80}$/; // wakeId.mjs WAKE_ID_RE

const isObj = (v) => typeof v === "object" && v !== null && !Array.isArray(v);
const isStr = (v, max) => typeof v === "string" && v.length <= max;
const utf8Len = (s) => new TextEncoder().encode(s).byteLength;
const isInt = (v) => typeof v === "number" && Number.isSafeInteger(v);

/** Only LF and tab as control characters (the sessions.say rule, F13); no C0, DEL, C1, lone surrogates. */
const HIDDEN = new RegExp("[\\u0000-\\u0008\\u000B-\\u001F\\u007F-\\u009F\\u200B-\\u200F\\u2028-\\u202E\\u2066-\\u2069\\uFEFF]");

export function textOk(s) {
  if (typeof s !== "string" || !s.isWellFormed()) return false;
  // eslint-disable-next-line no-control-regex
  return !HIDDEN.test(s);
}

/** body_json -> its object, or null when it is not a JSON object of at most MAX_BODY_JSON characters. */
function bodyObject(bodyJson) {
  if (typeof bodyJson !== "string" || bodyJson.length === 0 || bodyJson.length > MAX_BODY_JSON) return null;
  try {
    const o = JSON.parse(bodyJson);
    return isObj(o) && typeof o.origin_ts === "number" && Number.isFinite(o.origin_ts) ? o : null;
  } catch {
    return null;
  }
}

const sessionRef = (s) => isObj(s) && isStr(s.name, MAX_SESSION_NAME) && s.name.length > 0 && isStr(s.title ?? "", 400);
const sessionRows = (a) =>
  Array.isArray(a) &&
  a.length <= MAX_SESSION_ROWS &&
  a.every((s) => isObj(s) && isStr(s.name, MAX_SESSION_NAME) && isStr(s.title ?? "", 400) && isStr(s.state ?? "", 32));
const strList = (a, max = 2000) => Array.isArray(a) && a.length <= MAX_LINES && a.every((s) => isStr(s, max));

/** A down body (send, list_request) -> null when valid, else the 400 error code. */
export function checkDownBody(kind, body) {
  if (kind === "list_request") return null;
  if (typeof body.text !== "string" || body.text.length === 0) return "invalid_text";
  if (!textOk(body.text)) return "invalid_text";
  if (utf8Len(body.text) > MAX_TEXT_BYTES) return "text_too_long";
  if (body.session !== undefined && !(isStr(body.session, MAX_SESSION_NAME) && body.session.length > 0 && textOk(body.session)))
    return "invalid_body";
  if (body.set_default !== undefined && typeof body.set_default !== "boolean") return "invalid_body";
  return null;
}

/**
 * An up body -> {ref: the down id it names or null} when valid, else {error}. receipt and prompt
 * must name `for`; a reply may name `to`. The id's existence is the store's check (unknown_for).
 */
export function checkUpBody(kind, body) {
  const bad = { error: "invalid_body" };
  if (kind === "receipt") {
    if (!MESSAGE_ID_RE.test(body.for ?? "")) return bad;
    if (!RECEIPT_STATUSES.includes(body.status)) return bad;
    if (body.via !== undefined && !VIAS.includes(body.via)) return bad;
    if (body.reason !== undefined && !isStr(body.reason, 64)) return bad;
    if (body.detail !== undefined && !isStr(body.detail, MAX_DETAIL)) return bad;
    if (body.session !== undefined && !sessionRef(body.session)) return bad;
    if (body.sessions !== undefined && !sessionRows(body.sessions)) return bad;
    return { ref: body.for };
  }
  if (kind === "reply") {
    if (body.to !== undefined && !MESSAGE_ID_RE.test(body.to)) return bad;
    if (!sessionRef(body.session) || typeof body.unprompted !== "boolean") return bad;
    if (typeof body.text !== "string" || !textOk(body.text)) return { error: "invalid_text" };
    if (utf8Len(body.text) > MAX_TEXT_BYTES) return { error: "text_too_long" };
    return { ref: body.to ?? null };
  }
  if (kind === "prompt") {
    if (!MESSAGE_ID_RE.test(body.for ?? "") || !sessionRef(body.session) || typeof body.hidden !== "boolean") return bad;
    if (body.question !== undefined && !isStr(body.question, MAX_TEXT_BYTES)) return bad;
    if (body.context !== undefined && !strList(body.context)) return bad;
    if (body.lines !== undefined && !strList(body.lines)) return bad;
    if (body.options !== undefined && !(Array.isArray(body.options) && body.options.length <= MAX_LINES && body.options.every(isObj)))
      return bad;
    return { ref: body.for };
  }
  if (kind === "sessions") {
    if (!sessionRows(body.sessions)) return bad;
    if (body.default !== undefined && !isStr(body.default, MAX_SESSION_NAME)) return bad;
    return { ref: null };
  }
  if (kind === "signin") {
    // {for, origin_ts} and no other key: what is asked for, and by whom, never reaches the server (#2939).
    if (typeof body.for !== "string" || !SIGNIN_ID_RE.test(body.for) || !isInt(body.origin_ts)) return bad;
    return Object.keys(body).length === 2 ? { ref: null } : bad;
  }
  return bad;
}

/** POST /channel/send and /channel/post: {mac_id, kind, client_id, body_json}. */
function parseMessage(b, kinds, check) {
  if (!isObj(b)) return { error: "invalid_body" };
  const kind = b.kind ?? (kinds === DOWN_KINDS ? "send" : undefined);
  if (!kinds.includes(kind)) return { error: "invalid_body" };
  if (!MAC_ID_RE.test(b.mac_id ?? "") || !CLIENT_ID_RE.test(b.client_id ?? "")) return { error: "invalid_body" };
  if (kind === "signin" && Object.keys(b).length !== 4) return { error: "invalid_body" }; // no extra key out here either
  const body = bodyObject(b.body_json);
  if (!body) return { error: "invalid_body" };
  const c = check(kind, body);
  if (c && c.error) return { error: c.error };
  if (typeof c === "string") return { error: c };
  return {
    value: { mac_id: b.mac_id, kind, client_id: b.client_id.toLowerCase(), body_json: b.body_json, ref: c?.ref ?? null },
  };
}

export const parseSendRequest = (b) => parseMessage(b, DOWN_KINDS, checkDownBody);
export const parsePostRequest = (b) => parseMessage(b, UP_KINDS, checkUpBody);

/** POST /channel/enroll: {mac_id, enabled, wake_id?}. */
export function parseEnroll(b) {
  if (!isObj(b) || !MAC_ID_RE.test(b.mac_id ?? "") || typeof b.enabled !== "boolean") return { error: "invalid_body" };
  if (b.wake_id !== undefined && b.wake_id !== null && !(typeof b.wake_id === "string" && WAKE_ID_SHAPE.test(b.wake_id)))
    return { error: "invalid_wake_id" };
  return { value: { mac_id: b.mac_id, enabled: b.enabled, wake_id: b.wake_id ?? null } };
}

/** POST /channel/pull: {mac_id, after}. */
export function parsePull(b) {
  if (!isObj(b) || !MAC_ID_RE.test(b.mac_id ?? "")) return { error: "invalid_body" };
  const after = b.after ?? 0;
  if (!isInt(after) || after < 0) return { error: "invalid_body" };
  return { value: { mac_id: b.mac_id, after } };
}

const cursor = (raw) => {
  if (raw === undefined || raw === null || raw === "") return 0;
  if (!/^\d{1,15}$/.test(raw)) return null;
  return Number(raw);
};

/** GET /channel/feed?mac_id=&after_up=&after_down=&limit= (query strings; absent cursors are 0). */
export function parseFeedQuery(q) {
  const macId = q.mac_id ?? "";
  if (!MAC_ID_RE.test(macId)) return { error: "invalid_query" };
  const afterUp = cursor(q.after_up);
  const afterDown = cursor(q.after_down);
  let limit = q.limit === undefined || q.limit === "" ? FEED_DEFAULT : cursor(q.limit);
  if (afterUp === null || afterDown === null || limit === null) return { error: "invalid_query" };
  limit = Math.min(FEED_MAX, Math.max(1, limit));
  return { value: { mac_id: macId, after_up: afterUp, after_down: afterDown, limit } };
}

const hex = (buf) => [...new Uint8Array(buf)].map((x) => x.toString(16).padStart(2, "0")).join("");
export const sha256Hex = async (s) => hex(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s)));

/**
 * The string relay_sig signs (design 4.2 with expires_at removed, ruling OQ-2772), LF-joined:
 * prosper-channel-relay-v1, email, mac_id, id, seq, created_at, kind, client_id, sha256hex(body_json).
 */
export async function relayCanonical(m) {
  return [
    "prosper-channel-relay-v1",
    m.email,
    m.mac_id,
    m.id,
    String(m.seq),
    String(m.created_at),
    m.kind,
    m.client_id,
    await sha256Hex(m.body_json),
  ].join("\n");
}

/**
 * Trust rules 2 and 3 for a down message, over the store's one gate row:
 * {alert: 1 if the sender's tokenHash owns an `alert` push token of the account, mac_token: 1 if it is
 * any enrolled Mac's mac_token_hash of the account, device: 1 if mac_id is a devices row of the
 * account, enabled: 1 | 0 | null (no channel_macs row)}. -> null (allowed) or {status, error}.
 */
export function downDecision(g) {
  if (!g || !g.alert || g.mac_token) return { status: 403, error: "not_a_phone" };
  if (!g.device) return { status: 403, error: "forbidden" };
  if (g.enabled !== 1) return { status: 409, error: "mac_not_enrolled" };
  return null;
}

/**
 * The Mac side (pull, post) over {device, enabled, token_ok: 1 if the caller's tokenHash is that
 * mac's mac_token_hash}. -> null or {status, error}. A foreign signer (another Mac's or a phone's
 * Bearer) is 403 before the enrolment state is told.
 */
export function macDecision(g) {
  if (!g || !g.device) return { status: 403, error: "forbidden" };
  if (g.enabled === null || g.enabled === undefined) return { status: 409, error: "mac_not_enrolled" };
  if (!g.token_ok) return { status: 403, error: "forbidden" };
  if (g.enabled !== 1) return { status: 409, error: "mac_not_enrolled" };
  return null;
}

/** The generic alert text for an up message; null = no push (sessions). sound false = silent. */
export function alertText(kind, body) {
  if (kind === "reply") return { body: "New reply", sound: true };
  if (kind === "prompt") return { body: "A session is asking something", sound: true };
  if (kind === "receipt") {
    if (body.status === "delivered" || body.status === "delivered_unconfirmed") return { body: "Message delivered", sound: false };
    return { body: "Message not delivered", sound: true };
  }
  if (kind === "signin") return { body: "A sign-in is asked for", sound: true };
  return null;
}

/**
 * The APNs payload (design 4.4): title the Mac's name, a generic body, never content. kind "signin"
 * carries the sign-in request's id. Never a `session` key: an old phone app would open that session.
 */
export function channelAlertPayload(macId, macName, id, text, kind = "channel") {
  const aps = { alert: { title: macName, body: text.body }, "thread-id": macId };
  if (text.sound) aps.sound = "default";
  return { aps, mac_id: macId, kind, id };
}

/** A stored row -> the wire envelope (4.1 without origin_sig and expires_at). */
export function envelope(r) {
  const e = {
    v: PROTOCOL_V,
    id: r.id,
    seq: r.seq,
    dir: r.dir,
    kind: r.kind,
    mac_id: r.mac_id,
    email: r.email,
    client_id: r.client_id,
    created_at: r.created_at,
    body_json: r.body_json,
  };
  if (r.dir === "down") {
    e.relay_sig = r.relay_sig;
    e.state = r.state;
  }
  return e;
}
