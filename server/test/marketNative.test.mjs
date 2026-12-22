// #2634 (Ext v2 phase 8a): the Marketplace kind "native". Drives the real market.ts (node 24 strips its types) over
// node:sqlite with every migration applied, an in-memory KV and an in-memory R2 bucket that keeps R2's own rule (a put
// whose sha256 option does not match the bytes is refused and writes nothing). Workers' crypto.DigestStream and
// FixedLengthStream are stood in for here. Nothing leaves the process.
import { registerHooks } from "node:module";
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { createHash } from "node:crypto";
import { gzipSync } from "node:zlib";

registerHooks({
  resolve(spec, ctx, next) {
    if (spec.startsWith("./") && !/\.\w+$/.test(spec)) return next(`${spec}.ts`, ctx);
    return next(spec, ctx);
  },
});

// The two Workers stream classes storeArchive uses, as the runtime documents them.
crypto.DigestStream = class extends WritableStream {
  constructor(alg) {
    assert.equal(alg, "SHA-256");
    const h = createHash("sha256");
    let done;
    const digest = new Promise((r) => (done = r));
    super({ write: (chunk) => void h.update(chunk), close: () => done(new Uint8Array(h.digest()).buffer) });
    this.digest = digest;
  }
};
globalThis.FixedLengthStream = class extends TransformStream {
  constructor(n) {
    let seen = 0;
    super({
      transform(chunk, ctl) {
        seen += chunk.byteLength;
        if (seen > n) throw new Error("FixedLengthStream: too long");
        ctl.enqueue(chunk);
      },
      flush() {
        if (seen !== n) throw new Error("FixedLengthStream: too short");
      },
    });
  }
};

const { market, claimMessage, storeArchive } = await import("../src/market.ts");

const PUB = "publisher@example.com";
const OTHER = "publisher2@example.com";
const STRANGER = "stranger@example.com"; // signed in, never on the native allowlist
const MIXED = "Mixed.Case@Example.com"; // a session email in mixed case
const NOBODY = ""; // a session row with an empty email: never on any allowlist
const TOKEN = { [PUB]: "t-pub", [OTHER]: "t-other", [STRANGER]: "t-stranger", [MIXED]: "t-mixed", [NOBODY]: "t-nobody" };
/** The allowlist every passing row runs under: both publishers the rows publish as. */
const OPEN = { MARKET_NATIVE_PUBLISHERS: `${PUB},${OTHER}` };
const MIGRATIONS = new URL("../migrations/", import.meta.url);
const kp = await crypto.subtle.generateKey({ name: "Ed25519" }, true, ["sign", "verify"]);
const KEY = { priv: JSON.stringify(await crypto.subtle.exportKey("jwk", kp.privateKey)), pub: kp.publicKey };
// #2656: the pipeline's bearer and a market build key made here for the test (never a real key).
const BUILD_TOKEN = "build-token-for-tests-0123456789";
const buildKp = await crypto.subtle.generateKey({ name: "Ed25519" }, true, ["sign", "verify"]);
const BUILD_PUB = Buffer.from(await crypto.subtle.exportKey("raw", buildKp.publicKey)).toString("base64url");
const otherKp = await crypto.subtle.generateKey({ name: "Ed25519" }, true, ["sign", "verify"]);
/** base64url Ed25519 over the exact UTF-8 bytes of `text`, by the build key unless `key` says otherwise. */
const signText = async (text, key = buildKp.privateKey) =>
  Buffer.from(await crypto.subtle.sign("Ed25519", key, new TextEncoder().encode(text))).toString("base64url");
const verifyText = async (text, sigB64url) =>
  crypto.subtle.verify("Ed25519", buildKp.publicKey, Buffer.from(sigB64url, "base64url"), new TextEncoder().encode(text));
const sha = (b) => createHash("sha256").update(b).digest("hex");

function d1(db, log) {
  const make = (sql, args = []) => ({
    sql,
    bind: (...a) => make(sql, a),
    first: async () => (log.push(sql), db.prepare(sql).get(...args) ?? null),
    all: async () => (log.push(sql), { results: db.prepare(sql).all(...args).map((r) => ({ ...r })) }),
    run: async () => (log.push(sql), { meta: { changes: Number(db.prepare(sql).run(...args).changes) } }),
    runSync: () => db.prepare(sql).run(...args),
  });
  return {
    prepare: (sql) => make(sql),
    batch: async (stmts) => {
      log.push("BATCH");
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

async function drain(stream) {
  const parts = [];
  for await (const ch of stream) parts.push(Buffer.from(ch));
  return Buffer.concat(parts);
}

/** An in-memory R2 bucket: put reads the stream whole and, as R2 does, refuses (throws, writes nothing) when the
 *  sha256 option does not match. Every put is recorded. */
function r2() {
  const objects = new Map();
  const puts = [];
  return {
    objects,
    puts,
    put: async (key, body, opts = {}) => {
      const bytes = await drain(body);
      puts.push({ key, size: bytes.length, opts });
      if (opts.sha256 !== undefined && sha(bytes) !== opts.sha256) throw new Error("R2: sha256 mismatch");
      objects.set(key, bytes);
      return { key, size: bytes.length };
    },
    get: async (key) => {
      const b = objects.get(key);
      if (!b) return null;
      return { size: b.length, body: new Response(b).body };
    },
  };
}

function setup(vars = {}) {
  const raw = new DatabaseSync(":memory:");
  for (const f of readdirSync(MIGRATIONS).filter((n) => n.endsWith(".sql")).sort()) {
    raw.exec(readFileSync(new URL(f, MIGRATIONS), "utf8"));
  }
  for (const [email, token] of Object.entries(TOKEN)) {
    raw.prepare(`INSERT INTO sessions VALUES (?, ?, 0, 0, NULL)`).run(createHash("sha256").update(token).digest("hex"), email);
  }
  const kv = new Map();
  const log = [];
  const bucket = r2();
  const env = {
    DB: d1(raw, log),
    KV: {
      get: async (k, type) => {
        const v = kv.get(k);
        if (v === undefined) return null;
        return type === "arrayBuffer" ? new Uint8Array(v).buffer : String(v);
      },
      put: async (k, v) => void kv.set(k, v),
    },
    MARKET_ARCHIVES: bucket,
    SUPPORTER_SIGNING_JWK: KEY.priv,
    MARKET_BUILD_TOKEN: BUILD_TOKEN,
    MARKET_BUILD_PUBKEY: BUILD_PUB,
    ...OPEN,
    ...vars,
  };
  const pending = [];
  const ctx = { waitUntil: (p) => pending.push(p), passThroughOnException() {}, props: {} };
  const send = async (path, init = {}) => {
    const r = await market.request(path, init, env, ctx);
    await Promise.all(pending.splice(0));
    return r;
  };
  const req = async (path, init = {}) => {
    const r = await send(path, init);
    const text = await r.text();
    let json = null;
    try { json = JSON.parse(text); } catch {}
    return { status: r.status, text, json, headers: r.headers };
  };
  return { raw, env, kv, log, bucket, req, send };
}

/** The section 7 manifest for `archive`, with `over` laid on top (undefined drops a key). */
function manifest(id, archive, over = {}) {
  const m = {
    kind: "native",
    id,
    title: `T ${id}`,
    version: "1.0.0",
    app_bundle_id: `${id}.App`,
    appex_bundle_id: `${id}.App.ProsperUI`,
    min_macos: "15.0",
    min_prosper: "2.300.0",
    grants: ["feed.sessions"],
    source: { repo: "https://example.org/board.git", tag: "v1.0.0", commit: "0".repeat(40) },
    archive: { sha256: sha(archive), bytes: archive.length },
    ...over,
  };
  for (const k of Object.keys(m)) if (m[k] === undefined) delete m[k];
  return m;
}

const header = (envelope) => Buffer.from(JSON.stringify(envelope)).toString("base64url");

/** A body stream that counts how many chunks were pulled from it. */
function counted(bytes, pulled) {
  let at = 0;
  return new ReadableStream({
    pull(ctl) {
      pulled.n++;
      if (at >= bytes.length) return ctl.close();
      ctl.enqueue(new Uint8Array(bytes.subarray(at, at + 4096)));
      at += 4096;
    },
  }, { highWaterMark: 0 }); // no read-ahead: every pull is a read by the route
}

/** POST /publish/native as the build pipeline: `owner` goes into the manifest (last key), the manifest text is
 *  JSON.stringify of it (or `opts.text`), signed by the test build key (or `opts.signature`, or `opts.signer`).
 *  `opts.auth` overrides the Authorization header (null drops it); `opts.length` overrides Content-Length (null drops
 *  it); `opts.pulled` counts body pulls; `opts.rawHeader` replaces the whole X-Market-Manifest header. */
async function publishNative(t, owner, m, archive, opts = {}) {
  const text = opts.text ?? (m === null ? "null" : JSON.stringify({ ...m, owner }));
  const signature = "signature" in opts ? opts.signature : await signText(text, opts.signer);
  const headers = {
    "Content-Type": "application/zip",
    "X-Market-Manifest": opts.rawHeader ?? header({ manifest_text: text, signature }),
  };
  const auth = opts.auth === undefined ? `Bearer ${BUILD_TOKEN}` : opts.auth;
  if (auth !== null) headers.Authorization = auth;
  const length = opts.length === undefined ? String(archive.length) : opts.length;
  if (length !== null) headers["Content-Length"] = length;
  const pulled = opts.pulled ?? { n: 0 };
  return t.req("/publish/native", { method: "POST", headers, body: counted(archive, pulled), duplex: "half" });
}

const ARCHIVE = Buffer.from("PK\u0003\u0004 an example extension app archive ".repeat(500));
const marketSql = (t) => t.log.filter((s) => !/\bsessions\b/.test(s));
const ok = async (t, id, opts = {}) => {
  const a = opts.archive ?? Buffer.concat([ARCHIVE, Buffer.from(id)]);
  const r = await publishNative(t, opts.email ?? PUB, manifest(id, a, opts.over), a);
  return { r, a };
};

/** A refusal that read no body, spent no market D1 statement, put nothing in R2 and charged no rate-limit unit. */
function nothingSpent(t, r, pulled, status, error, why) {
  assert.equal(r.status, status, `${why}: ${r.text}`);
  assert.equal(r.json.error, error, why);
  assert.ok(Object.values(r.json).every((v) => typeof v === "string"), `${why}: string-only body`);
  assert.equal(pulled.n, 0, `${why}: no body read`);
  assert.deepEqual(marketSql(t), [], `${why}: no market D1 statement`);
  assert.equal(t.bucket.puts.length, 0, `${why}: no R2 put`);
  assert.equal(t.kv.size, 0, `${why}: no KV write`);
}

/** A refusal that also left no listing, no version and nothing in R2. */
function refusedClean(t, r, pulled, status, error, why) {
  nothingSpent(t, r, pulled, status, error, why);
  assert.deepEqual(r.json, { error }, `${why}: body`);
  assert.equal(t.raw.prepare(`SELECT count(*) AS n FROM packages`).get().n, 0, `${why}: no listing`);
  assert.equal(t.raw.prepare(`SELECT count(*) AS n FROM package_versions`).get().n, 0, `${why}: no version`);
  assert.equal(t.bucket.objects.size, 0, `${why}: nothing in R2`);
}

test("native publish needs the build token first: missing, wrong or unset answers 401 before anything is read or spent", async () => {
  const id = "io.github.example.board";
  const a = Buffer.concat([ARCHIVE, Buffer.from(id)]);
  const refused = async (vars, auth, why, opts = {}) => {
    const t = setup(vars), pulled = { n: 0 };
    const r = await publishNative(t, PUB, manifest(id, a), a, { pulled, auth, ...opts });
    refusedClean(t, r, pulled, 401, "unauthorized", why);
  };
  await refused({}, null, "no Authorization header");
  await refused({}, "Bearer wrong-token", "a wrong token");
  await refused({}, `Bearer ${BUILD_TOKEN}x`, "the token with a byte more");
  await refused({}, `Bearer ${BUILD_TOKEN.slice(0, -1)}`, "the token with a byte less");
  await refused({}, BUILD_TOKEN, "the token without the Bearer scheme");
  await refused({}, `Bearer  ${BUILD_TOKEN}`, "an extra space");
  await refused({}, "Bearer ", "an empty bearer");
  await refused({}, `Bearer ${TOKEN[PUB]}`, "a user's session token no longer opens the route");
  // unset or empty closes it, even to a request that carries an empty bearer
  await refused({ MARKET_BUILD_TOKEN: undefined }, `Bearer ${BUILD_TOKEN}`, "token unset");
  await refused({ MARKET_BUILD_TOKEN: "" }, "Bearer ", "token empty");
  // first: before the pubkey, the header, the owner or the length is looked at
  await refused({ MARKET_BUILD_PUBKEY: undefined }, "Bearer wrong", "before the pubkey");
  await refused({}, null, "before the header", { rawHeader: "!!not base64url!!" });
  await refused({ MARKET_NATIVE_PUBLISHERS: undefined }, null, "before the owner");
  await refused({}, null, "before the length", { length: null });
});

test("the build token is compared in constant time: both sides hashed, then timingSafeEqual", async () => {
  // Not observable from a reply: the source is the evidence. A plain === on the tokens would pass every row above.
  const src = readFileSync(new URL("../src/market.ts", import.meta.url), "utf8");
  const fn = src.slice(src.indexOf("async function buildTokenOk("), src.indexOf("async function buildKey("));
  assert.match(fn, /return timingSafeEqual\(await sha256Hex\(given\), await sha256Hex\(expected\)\);/);
  assert.doesNotMatch(fn, /[!=]==?\s*(given|expected)\b|\b(given|expected)\s*[!=]==?/, "no plain compare of the tokens");
});

test("MARKET_BUILD_PUBKEY unset or malformed: every native publish is refused 503 before the header is read", async () => {
  const id = "io.github.example.board";
  const a = Buffer.concat([ARCHIVE, Buffer.from(id)]);
  const raw = Buffer.from(await crypto.subtle.exportKey("raw", buildKp.publicKey));
  for (const [pubkey, why] of [
    [undefined, "unset"],
    ["", "empty"],
    ["not-a-key", "not a key"],
    [raw.toString("base64"), "padded standard base64"],
    [raw.subarray(1).toString("base64url"), "31 bytes"],
    [Buffer.concat([raw, Buffer.from([1])]).toString("base64url"), "33 bytes"],
    [` ${BUILD_PUB}`, "a leading space"],
  ]) {
    const t = setup({ MARKET_BUILD_PUBKEY: pubkey }), pulled = { n: 0 };
    const r = await publishNative(t, PUB, manifest(id, a), a, { pulled });
    refusedClean(t, r, pulled, 503, "native_publish_unconfigured", why);
    // before the header is decoded: a header that is not even base64url is still the 503
    const u = setup({ MARKET_BUILD_PUBKEY: pubkey }), p = { n: 0 };
    const broken = await publishNative(u, PUB, manifest(id, a), a, { pulled: p, rawHeader: "!!not base64url!!" });
    refusedClean(u, broken, p, 503, "native_publish_unconfigured", `${why}, broken header`);
  }
  // the same request publishes once the key is set
  const t = setup();
  assert.equal((await publishNative(t, PUB, manifest(id, a), a)).status, 200);
});

test("a manifest signature that does not verify against the build key is refused 403 before the manifest is used", async () => {
  const id = "io.github.example.board";
  const a = Buffer.concat([ARCHIVE, Buffer.from(id)]);
  const text = JSON.stringify({ ...manifest(id, a), owner: PUB });
  const good = await signText(text);
  const flipped = Buffer.from(good, "base64url");
  flipped[10] ^= 1;
  for (const [opts, why] of [
    [{ text, signer: otherKp.privateKey }, "signed by another key"],
    [{ text, signature: await signText(JSON.stringify({ ...manifest(id, a, { version: "9.0.0" }), owner: PUB })) }, "a signature over different text"],
    [{ text: `${text} `, signature: good }, "the signed text plus a space: other bytes, the same JSON"],
    [{ text: JSON.stringify({ ...manifest(id, a), owner: OTHER }), signature: good }, "the owner swapped after signing"],
    [{ text, signature: flipped.toString("base64url") }, "one bit flipped"],
    [{ text, signature: "A".repeat(86) }, "well-formed but not a signature"],
  ]) {
    const t = setup(), pulled = { n: 0 };
    const r = await publishNative(t, PUB, null, a, { pulled, ...opts });
    refusedClean(t, r, pulled, 403, "manifest_signature_invalid", why);
  }
  // a text with a lone surrogate has no UTF-8 form: refused as a body before any signature is weighed
  const lone = text.replace('"T io', '"\ud800T io');
  assert.notEqual(lone, text);
  const t = setup(), pulled = { n: 0 };
  const r = await publishNative(t, PUB, null, a, { pulled, text: lone });
  refusedClean(t, r, pulled, 400, "invalid_body", "lone surrogate");
  // not a string, or missing: the envelope is refused as a body
  for (const env of [{ manifest_text: { kind: "native" }, signature: good }, { signature: good }, { manifest: JSON.parse(text), signature: good }]) {
    const u = setup(), p = { n: 0 };
    const res = await publishNative(u, PUB, null, a, { pulled: p, rawHeader: header(env) });
    refusedClean(u, res, p, 400, "invalid_body", JSON.stringify(Object.keys(env)));
  }
  // a signed text that is not JSON
  const u = setup(), p = { n: 0 };
  const notJson = await publishNative(u, PUB, null, a, { pulled: p, text: "kind = \"native\"" });
  refusedClean(u, notJson, p, 400, "invalid_body", "signed, not JSON");
});

test("native publishing is closed unless MARKET_NATIVE_PUBLISHERS lists the manifest's owner; a refusal reads and writes nothing", async () => {
  const id = "io.github.example.board";
  const a = Buffer.concat([ARCHIVE, Buffer.from(id)]);
  const refused = async (vars, owner, why, opts = {}) => {
    const t = setup(vars), pulled = { n: 0 };
    const r = await publishNative(t, owner, manifest(id, a), a, { pulled, ...opts });
    refusedClean(t, r, pulled, 403, "native_publish_closed", why);
  };
  // unset (the shipped default) and empty refuse every author, the owners of every other row included
  for (const email of [PUB, OTHER]) {
    await refused({ MARKET_NATIVE_PUBLISHERS: undefined }, email, `unset, ${email}`);
    await refused({ MARKET_NATIVE_PUBLISHERS: "" }, email, `empty, ${email}`);
    await refused({ MARKET_NATIVE_PUBLISHERS: " , ,, " }, email, `only separators, ${email}`);
  }
  // an owner not on the list, and a near miss of a listed one
  await refused({ MARKET_NATIVE_PUBLISHERS: `${PUB}` }, STRANGER, "unlisted owner");
  await refused({ MARKET_NATIVE_PUBLISHERS: `x${PUB},${PUB}x, publisher@example` }, PUB, "near misses only");
  // an empty entry never admits an empty, missing or non-string owner
  await refused({ MARKET_NATIVE_PUBLISHERS: `${PUB}, ,` }, NOBODY, "empty owner");
  await refused({ MARKET_NATIVE_PUBLISHERS: `${PUB}, ,` }, NOBODY, "no owner key", { text: JSON.stringify(manifest(id, a)) });
  await refused({}, NOBODY, "owner not a string", { text: JSON.stringify({ ...manifest(id, a), owner: [PUB] }) });
  // the length is never weighed for a refused owner
  await refused({ MARKET_NATIVE_PUBLISHERS: undefined }, PUB, "before the length", { length: null });

  // listed: trimmed and compared case-insensitively, on the list's side and on the owner's side
  for (const [list, email] of [
    [`${PUB}`, PUB],
    [`  ${PUB.toUpperCase()}  `, PUB],
    [`someone@example.org,\t Publisher@Example.COM ,other@example.org`, PUB],
    [`${PUB}, mixed.case@example.com`, MIXED],
  ]) {
    const t = setup({ MARKET_NATIVE_PUBLISHERS: list });
    const r = await publishNative(t, email, manifest(id, a), a);
    assert.equal(r.status, 200, `${JSON.stringify(list)} admits ${email}: ${r.text}`);
    assert.equal(r.json.ok, true);
    assert.deepEqual([...t.bucket.objects.keys()], [`native/${sha(a)}`], `${email}: stored`);
    assert.equal(t.raw.prepare(`SELECT owner_email FROM packages WHERE id = ?`).get(id).owner_email, email.toLowerCase(), "the new listing's owner is the manifest's");
  }
});

test("a new version of a native listing must name the same owner (case-insensitively); another allowlisted author is refused", async () => {
  const id = "io.github.example.board";
  const t = setup();
  assert.equal((await ok(t, id)).r.status, 200);
  const a = Buffer.from("version two");
  const pulled = { n: 0 };
  const other = await publishNative(t, OTHER, manifest(id, a, { version: "1.1.0" }), a, { pulled });
  assert.equal(other.status, 403, other.text);
  assert.deepEqual(other.json, { error: "not_owner" });
  assert.equal(pulled.n, 0, "no body read");
  assert.equal(t.bucket.puts.length, 1, "no R2 put");
  assert.equal(t.raw.prepare(`SELECT latest_version, owner_email FROM packages WHERE id = ?`).get(id).owner_email, PUB);
  // the same author in another case is the same owner, and a stored owner in another case still matches
  const same = await publishNative(t, PUB.toUpperCase(), manifest(id, a, { version: "1.1.0" }), a);
  assert.equal(same.status, 200, `the owner in upper case: ${same.text}`);
  t.raw.prepare(`UPDATE packages SET owner_email = ? WHERE id = ?`).run(" Publisher@Example.COM", id);
  const b = Buffer.from("version three");
  const stored = await publishNative(t, PUB, manifest(id, b, { version: "1.2.0" }), b);
  assert.equal(stored.status, 200, `a stored owner in another case: ${stored.text}`);
  assert.equal(t.raw.prepare(`SELECT latest_version FROM packages WHERE id = ?`).get(id).latest_version, "1.2.0");
});

test("native publish then download: rows keep the manifest, size, hash and both signatures; the archive streams back", async () => {
  const t = setup();
  const { r, a } = await ok(t, "io.github.example.board");
  assert.equal(r.status, 200, r.text);
  assert.deepEqual(r.json, { ok: true, id: "io.github.example.board", version: "1.0.0", sha256: sha(a), kind: "native" });
  assert.deepEqual([...t.bucket.objects.keys()], [`native/${sha(a)}`], "R2 keyed by sha256");
  assert.equal(t.bucket.puts.at(-1).opts.sha256, sha(a), "R2 checks the hash itself");
  assert.equal(t.kv.has(`pkg:io.github.example.board:1.0.0`), false, "no KV artifact");
  const v = t.raw.prepare(`SELECT * FROM package_versions WHERE package_id = ?`).get("io.github.example.board");
  const text = JSON.stringify({ ...manifest("io.github.example.board", a), owner: PUB });
  const SIG = await signText(text);
  assert.equal(v.manifest, text, "the signed text, stored verbatim");
  assert.equal(v.size, a.length);
  assert.equal(v.sha256, sha(a));
  assert.equal(v.manifest_signature, SIG);
  assert.equal(v.artifact_key, `native/${sha(a)}`);
  const p = t.raw.prepare(`SELECT kind, app_bundle_id, appex_bundle_id, title, name FROM packages WHERE id = ?`).get("io.github.example.board");
  assert.deepEqual({ ...p }, {
    kind: "native",
    app_bundle_id: "io.github.example.board.App",
    appex_bundle_id: "io.github.example.board.App.ProsperUI",
    title: "T io.github.example.board",
    name: "T io.github.example.board",
  });

  const dl = await t.req("/download/io.github.example.board/1.0.0");
  assert.equal(dl.status, 200, dl.text);
  assert.equal(dl.json.kind, "native");
  assert.equal(dl.json.size, a.length);
  assert.equal(dl.json.manifest_signature, SIG);
  assert.equal(dl.json.manifest_text, text);
  assert.equal(dl.json.blob, undefined, "no base64 blob for a native version");
  assert.deepEqual(dl.json.manifest, { ...manifest("io.github.example.board", a), owner: PUB });
  const claim = claimMessage({ id: dl.json.id, version: dl.json.version, sha256: dl.json.sha256, publisher_email: dl.json.publisher_email, published_at: dl.json.published_at });
  assert.equal(await crypto.subtle.verify("Ed25519", KEY.pub, Buffer.from(dl.json.signature, "base64url"), new TextEncoder().encode(claim)), true);
  assert.equal(dl.json.archive, "/market/archive/io.github.example.board/1.0.0");
  assert.equal(t.raw.prepare(`SELECT downloads FROM packages WHERE id = ?`).get("io.github.example.board").downloads, 1);

  const res = await t.send("/archive/io.github.example.board/1.0.0");
  assert.equal(res.status, 200);
  assert.equal(res.headers.get("content-type"), "application/zip");
  assert.equal(res.headers.get("content-length"), String(a.length));
  assert.equal(res.headers.get("x-archive-sha256"), sha(a));
  assert.equal(res.headers.get("content-disposition"), 'attachment; filename="extension.zip"');
  assert.equal(res.headers.get("x-content-type-options"), "nosniff");
  assert.deepEqual(await drain(res.body), a, "the stored bytes, streamed");
});

test("manifest_text is stored and served byte for byte as signed: whitespace, key order and non-ASCII kept; other kinds carry none", async () => {
  const id = "io.github.example.board";
  const a = Buffer.concat([ARCHIVE, Buffer.from(id)]);
  const m = { owner: ` ${MIXED} `, ...manifest(id, a, { title: "Böard ✓ \"quoted\"", description: "line one\nline two" }) };
  // pretty-printed, owner first, a trailing newline and a CRLF: none of it survives a JSON round trip
  const text = `${JSON.stringify(m, null, 2).replace("\n", "\r\n")}\n`;
  assert.notEqual(JSON.stringify(JSON.parse(text)), text);
  const t = setup({ MARKET_NATIVE_PUBLISHERS: MIXED.toLowerCase() });
  const r = await publishNative(t, MIXED, null, a, { text });
  assert.equal(r.status, 200, r.text);
  assert.equal(t.raw.prepare(`SELECT manifest FROM package_versions WHERE package_id = ?`).get(id).manifest, text);
  assert.equal(t.raw.prepare(`SELECT owner_email FROM packages WHERE id = ?`).get(id).owner_email, MIXED.toLowerCase());
  const dl = await t.req(`/download/${id}/1.0.0`);
  assert.equal(dl.status, 200, dl.text);
  assert.equal(dl.json.manifest_text, text, "the exact text");
  assert.deepEqual(Buffer.from(dl.json.manifest_text, "utf8"), Buffer.from(text, "utf8"), "the exact bytes");
  assert.equal(await verifyText(dl.json.manifest_text, dl.json.manifest_signature), true, "the client's check holds");
  assert.deepEqual(dl.json.manifest, JSON.parse(text));
  // an extension's download is unchanged: no manifest_text
  assert.equal((await jsonPublish(t, "io.github.example.ext", "1.0.0")).status, 200);
  const ext = await t.req("/download/io.github.example.ext/1.0.0");
  assert.equal(ext.status, 200, ext.text);
  assert.equal("manifest_text" in ext.json, false);
});

test("native: an own-windows-only app (no appex) publishes with a NULL appex_bundle_id", async () => {
  const t = setup();
  const { r } = await ok(t, "io.github.example.solo", { over: { appex_bundle_id: undefined } });
  assert.equal(r.status, 200, r.text);
  assert.equal(t.raw.prepare(`SELECT appex_bundle_id FROM packages WHERE id = ?`).get("io.github.example.solo").appex_bundle_id, null);
  const n = await ok(t, "io.github.example.solo2", { over: { appex_bundle_id: null } });
  assert.equal(n.r.status, 200, n.r.text);
});

test("native: an app or appex bundle id that is not reverse-DNS is refused before anything is read or spent", async () => {
  const bad = ["Board", "io.example.Bo ard", "io..example", ".io.example", "io.example.", "io.example_x", "io.example/x",
    "io.exämple.x", "", `io.${"a".repeat(126)}`, 5, ["io.example.x"]];
  for (const field of ["app_bundle_id", "appex_bundle_id"]) {
    for (const v of bad) {
      const t = setup();
      const pulled = { n: 0 };
      const r = await publishNative(t, PUB, manifest("io.github.example.board", ARCHIVE, { [field]: v }), ARCHIVE, { pulled });
      nothingSpent(t, r, pulled, 400, "invalid_bundle_id", `${field}=${JSON.stringify(v)}`);
    }
  }
  const t = setup();
  const missing = await publishNative(t, PUB, manifest("io.github.example.board", ARCHIVE, { app_bundle_id: undefined }), ARCHIVE);
  assert.equal(missing.json.error, "invalid_bundle_id", "app_bundle_id is required");
  const same = await publishNative(t, PUB, manifest("io.github.example.board", ARCHIVE, { app_bundle_id: "io.example.A", appex_bundle_id: "IO.example.a" }), ARCHIVE);
  assert.equal(same.json.error, "invalid_bundle_id", "one id cannot name both the app and the appex");
  // the edges that pass: digits, '-', upper case, exactly 128
  for (const v of ["io.example-1.Board2", "A.B", `io.${"a".repeat(125)}`]) {
    const u = setup();
    const r = await publishNative(u, PUB, manifest("io.github.example.board", ARCHIVE, { app_bundle_id: v, appex_bundle_id: undefined }), ARCHIVE);
    assert.equal(r.status, 200, `${v}: ${r.text}`);
  }
});

test("native: an id in eu.illegible.prosper (the name itself or under it, any case) is refused; a lookalike is not", async () => {
  for (const id of ["eu.illegible.prosper", "eu.illegible.prosper.board", "EU.Illegible.Prosper.x.y", "com.prosper.board"]) {
    const t = setup();
    const pulled = { n: 0 };
    const r = await publishNative(t, PUB, manifest(id, ARCHIVE, { app_bundle_id: "io.example.App", appex_bundle_id: undefined }), ARCHIVE, { pulled });
    nothingSpent(t, r, pulled, 400, "reserved_id", id);
  }
  for (const field of ["app_bundle_id", "appex_bundle_id"]) {
    for (const v of ["eu.illegible.prosper", "eu.illegible.prosper.Board", "Eu.Illegible.Prosper.ProsperUI"]) {
      const t = setup();
      const pulled = { n: 0 };
      const r = await publishNative(t, PUB, manifest("io.github.example.board", ARCHIVE, { [field]: v }), ARCHIVE, { pulled });
      nothingSpent(t, r, pulled, 400, "reserved_bundle_id", `${field}=${v}`);
    }
  }
  const t = setup();
  const r = await ok(t, "eu.illegible.prosperous.board");
  assert.equal(r.r.status, 200, `a lookalike outside the namespace: ${r.r.text}`);
});

test("native: an app or appex id another listing holds is refused, both columns against both ids, any case, any status", async () => {
  const held = { app_bundle_id: "io.example.Held", appex_bundle_id: "io.example.Held.UI" };
  const claims = [
    { app_bundle_id: "io.example.Held", appex_bundle_id: undefined },
    { app_bundle_id: "io.example.Held.UI", appex_bundle_id: undefined },
    { app_bundle_id: "io.example.Mine", appex_bundle_id: "io.example.Held" },
    { app_bundle_id: "io.example.Mine", appex_bundle_id: "io.example.Held.UI" },
    { app_bundle_id: "IO.EXAMPLE.HELD", appex_bundle_id: undefined },
  ];
  for (const yanked of [false, true]) {
    for (const claim of claims) {
      const t = setup();
      assert.equal((await ok(t, "io.github.example.first", { over: held })).r.status, 200);
      if (yanked) t.raw.prepare(`UPDATE packages SET status = 'yanked' WHERE id = ?`).run("io.github.example.first");
      const puts = t.bucket.puts.length;
      const a = Buffer.from("another app");
      const r = await publishNative(t, OTHER, manifest("io.github.example.second", a, claim), a);
      assert.equal(r.status, 409, `${JSON.stringify(claim)} yanked=${yanked}: ${r.text}`);
      assert.equal(r.json.error, "bundle_id_taken");
      assert.equal(t.bucket.puts.length, puts, "no R2 put");
      assert.equal(t.raw.prepare(`SELECT COUNT(*) n FROM packages WHERE id = ?`).get("io.github.example.second").n, 0);
    }
  }
  const t = setup();
  await ok(t, "io.github.example.first", { over: held });
  const free = await ok(t, "io.github.example.second", { email: OTHER, over: { app_bundle_id: "io.example.Other", appex_bundle_id: "io.example.Other.UI" } });
  assert.equal(free.r.status, 200, free.r.text);
  // The index stands behind the check: a row that reaches D1 with a held id fails.
  assert.throws(() => t.raw.prepare(`UPDATE packages SET app_bundle_id = 'IO.example.held' WHERE id = ?`).run("io.github.example.second"), /UNIQUE/);
});

test("native: an update may not change the app or appex bundle id; the same ids publish", async () => {
  const changes = [
    { app_bundle_id: "io.example.Board2" },
    { appex_bundle_id: "io.example.Board.Other" },
    { appex_bundle_id: undefined },
    { app_bundle_id: "io.example.board" }, // case alone is a change too: the stored id is what the peer check matches
  ];
  for (const change of changes) {
    const t = setup();
    const first = { app_bundle_id: "io.example.Board", appex_bundle_id: "io.example.Board.ProsperUI" };
    assert.equal((await ok(t, "io.github.example.board", { over: first })).r.status, 200);
    const puts = t.bucket.puts.length;
    const a = Buffer.from("version two");
    const r = await publishNative(t, PUB, manifest("io.github.example.board", a, { ...first, version: "1.1.0", ...change }), a);
    assert.equal(r.status, 409, `${JSON.stringify(change)}: ${r.text}`);
    assert.equal(r.json.error, "bundle_id_change");
    assert.equal(t.bucket.puts.length, puts, "no R2 put");
    assert.equal(t.raw.prepare(`SELECT latest_version FROM packages WHERE id = ?`).get("io.github.example.board").latest_version, "1.0.0");
  }
  const t = setup();
  const solo = { app_bundle_id: "io.example.Solo", appex_bundle_id: undefined };
  await ok(t, "io.github.example.solo", { over: solo });
  const added = await publishNative(t, PUB, manifest("io.github.example.solo", ARCHIVE, { ...solo, version: "1.1.0", appex_bundle_id: "io.example.Solo.UI" }), ARCHIVE);
  assert.equal(added.json.error, "bundle_id_change", "an appex added later is a change");
  const same = await publishNative(t, PUB, manifest("io.github.example.solo", ARCHIVE, { ...solo, version: "1.1.0" }), ARCHIVE);
  assert.equal(same.status, 200, same.text);
  assert.equal(t.raw.prepare(`SELECT latest_version FROM packages WHERE id = ?`).get("io.github.example.solo").latest_version, "1.1.0");
});

const jsonPublish = (t, id, version, extra = {}) => {
  // The smallest tar the extension route takes (root dir + one file), gzipped.
  const entry = (name, type, data = "") => {
    const d = Buffer.from(data);
    const h = Buffer.alloc(512);
    h.write(name, 0);
    h.write("0000644\0", 100); h.write("0000000\0", 108); h.write("0000000\0", 116);
    h.write(`${d.length.toString(8).padStart(11, "0")}\0`, 124);
    h.write("00000000000\0", 136); h.write(type, 156); h.write("ustar\u000000", 257);
    h.write("        ", 148);
    let s = 0;
    for (const b of h) s += b;
    h.write(`${s.toString(8).padStart(6, "0")}\0 `, 148);
    return [h, d, Buffer.alloc((512 - (d.length % 512)) % 512)];
  };
  const tarball = Buffer.concat([...entry("./", "5"), ...entry("./init.lua", "0", "return {}\n"), Buffer.alloc(1024)]);
  return t.req("/publish", {
    method: "POST",
    headers: { Authorization: `Bearer ${TOKEN[PUB]}`, "Content-Type": "application/json" },
    body: JSON.stringify({
      manifest: { id, version, name: id, title: id, author: "Example Author", description: "d" },
      blob: gzipSync(tarball).toString("base64"),
      ...extra,
    }),
  });
};

test("kind_change: a native listing never swaps with any other kind, either way", async () => {
  for (const other of [{}, { kind: "theme", preview: { themes: [] } }, { kind: "kit", preview: { pieces: [] } }]) {
    // native first, then another kind on the JSON route
    const t = setup();
    assert.equal((await ok(t, "io.github.example.x")).r.status, 200);
    const r = await jsonPublish(t, "io.github.example.x", "1.1.0", other);
    assert.equal(r.status, 409, `native -> ${other.kind ?? "extension"}: ${r.text}`);
    assert.equal(r.json.error, "kind_change");
    assert.equal(t.raw.prepare(`SELECT kind FROM packages WHERE id = ?`).get("io.github.example.x").kind, "native");
    // another kind first, then native
    const u = setup();
    assert.equal((await jsonPublish(u, "io.github.example.y", "1.0.0", other)).status, 200);
    const a = Buffer.from("app");
    const n = await publishNative(u, PUB, manifest("io.github.example.y", a, { version: "1.1.0" }), a);
    assert.equal(n.status, 409, `${other.kind ?? "extension"} -> native: ${n.text}`);
    assert.equal(n.json.error, "kind_change");
    assert.equal(u.bucket.puts.length, 0, "no R2 put");
  }
  // native -> native goes on
  const t = setup();
  await ok(t, "io.github.example.z");
  const a = Buffer.from("z two");
  assert.equal((await publishNative(t, PUB, manifest("io.github.example.z", a, { version: "1.1.0" }), a)).status, 200);
});

test("the JSON publish route refuses kind native instead of listing it as an extension", async () => {
  const t = setup();
  const r = await jsonPublish(t, "io.github.example.x", "1.0.0", { kind: "native" });
  assert.equal(r.status, 400);
  assert.deepEqual(r.json, { error: "native_publish_route" });
  assert.deepEqual(marketSql(t), []);
  assert.equal(t.kv.size, 0);
});

test("the cap is checked from the manifest and the declared length before one byte of the body is read", async () => {
  const cap = 4096;
  const vars = { MARKET_NATIVE_MAX_BYTES: String(cap) };
  const big = Buffer.alloc(cap + 1, 7);
  // the manifest declares more than the cap
  let t = setup(vars), pulled = { n: 0 };
  let r = await publishNative(t, PUB, manifest("io.github.example.big", big), big, { pulled });
  nothingSpent(t, r, pulled, 413, "too_large", "manifest bytes over the cap");
  assert.equal(r.json.max, String(cap));
  // the manifest's size alone decides it: with no Content-Length the answer is still the size, not 411
  t = setup(vars); pulled = { n: 0 };
  r = await publishNative(t, PUB, manifest("io.github.example.big", big), big, { pulled, length: null });
  nothingSpent(t, r, pulled, 413, "too_large", "manifest bytes over the cap, no Content-Length");
  // a Content-Length over the cap under a manifest within it
  const small = Buffer.alloc(10, 1);
  t = setup(vars); pulled = { n: 0 };
  r = await publishNative(t, PUB, manifest("io.github.example.big", small), small, { pulled, length: String(cap + 1) });
  nothingSpent(t, r, pulled, 413, "too_large", "Content-Length over the cap");
  // no Content-Length, or not plain digits
  for (const length of [null, "abc", "-1", "1e3"]) {
    t = setup(vars); pulled = { n: 0 };
    r = await publishNative(t, PUB, manifest("io.github.example.big", small), small, { pulled, length });
    nothingSpent(t, r, pulled, 411, "length_required", `Content-Length ${length}`);
  }
  // a Content-Length that is not the manifest's size
  t = setup(vars); pulled = { n: 0 };
  r = await publishNative(t, PUB, manifest("io.github.example.big", small), small, { pulled, length: "11" });
  nothingSpent(t, r, pulled, 400, "size_mismatch", "Content-Length != archive.bytes");
  // exactly the cap is accepted; the default cap is 64 MiB
  const edge = Buffer.alloc(cap, 3);
  t = setup(vars);
  r = await publishNative(t, PUB, manifest("io.github.example.edge", edge), edge);
  assert.equal(r.status, 200, r.text);
  t = setup(); pulled = { n: 0 };
  const huge = manifest("io.github.example.huge", small, { archive: { sha256: sha(small), bytes: 67_108_865 } });
  r = await publishNative(t, PUB, huge, small, { pulled, length: "67108865" });
  nothingSpent(t, r, pulled, 413, "too_large", "default cap");
  assert.equal(r.json.max, "67108864");
});

test("a body whose sha256 is not the manifest's is refused: nothing listed, and the key's earlier object is not replaced", async () => {
  const t = setup();
  const good = Buffer.from("the good archive bytes.");
  assert.equal((await ok(t, "io.github.example.good", { archive: good })).r.status, 200);
  const forged = Buffer.from("the forged archive byte");
  assert.equal(forged.length, good.length);
  // claims the good archive's hash and size, sends other bytes
  const r = await publishNative(t, OTHER, manifest("io.github.example.forged", forged, { archive: { sha256: sha(good), bytes: good.length } }), forged);
  assert.equal(r.status, 400, r.text);
  assert.deepEqual(r.json, { error: "sha256_mismatch" });
  assert.deepEqual(t.bucket.objects.get(`native/${sha(good)}`), good, "the stored object is untouched");
  assert.equal(t.raw.prepare(`SELECT COUNT(*) n FROM packages WHERE id = ?`).get("io.github.example.forged").n, 0);
  assert.equal(t.raw.prepare(`SELECT COUNT(*) n FROM package_versions WHERE package_id = ?`).get("io.github.example.forged").n, 0);
  // a fresh key: nothing is left behind
  const u = setup();
  const other = Buffer.from("x".repeat(64));
  const r2 = await publishNative(u, PUB, manifest("io.github.example.x", other, { archive: { sha256: "a".repeat(64), bytes: other.length } }), other);
  assert.deepEqual(r2.json, { error: "sha256_mismatch" });
  assert.equal(u.bucket.objects.size, 0);
});

test("storeArchive answers from its own count and hash: short, long, mismatched, a failing store, and ok", async () => {
  const bytes = Buffer.from("0123456789".repeat(1000));
  const stream = (b) => new Response(b).body;
  const bucket = () => r2();
  assert.equal(await storeArchive(bucket(), "k", stream(bytes), bytes.length, sha(bytes)), "ok");
  assert.equal(await storeArchive(bucket(), "k", stream(bytes.subarray(1)), bytes.length, sha(bytes)), "size_mismatch", "short");
  assert.equal(await storeArchive(bucket(), "k", stream(Buffer.concat([bytes, Buffer.from("!")])), bytes.length, sha(bytes)), "size_mismatch", "long");
  assert.equal(await storeArchive(bucket(), "k", stream(bytes), bytes.length, "b".repeat(64)), "sha256_mismatch");
  // a store that refuses without reading, and one that reads it all and then fails
  const dead = { put: async () => { throw new Error("R2 down"); } };
  assert.equal(await storeArchive(dead, "k", stream(bytes), bytes.length, sha(bytes)), "storage_failed");
  const late = { put: async (_k, body) => { await drain(body); throw new Error("R2 commit failed"); } };
  assert.equal(await storeArchive(late, "k", stream(bytes), bytes.length, sha(bytes)), "storage_failed");
  // R2 refusing a mismatch is answered as the mismatch, not as a storage failure
  const strict = bucket();
  assert.equal(await storeArchive(strict, "k", stream(bytes), bytes.length, "c".repeat(64)), "sha256_mismatch");
  assert.equal(strict.objects.size, 0);
});

test("native manifest refusals: kind, id, version, title, archive, fields, signature, header", async () => {
  const rows = [
    [{ kind: "extension" }, "invalid_kind"],
    [{ kind: undefined }, "invalid_kind"],
    [{ id: "noDots" }, "invalid_id"],
    [{ id: `io.${"a".repeat(130)}` }, "invalid_id"],
    [{ version: "1.0" }, "invalid_version"],
    [{ title: "" }, "missing_fields"],
    [{ title: 5 }, "missing_fields"],
    [{ archive: undefined }, "invalid_archive"],
    [{ archive: [] }, "invalid_archive"],
    [{ archive: { sha256: "ABC", bytes: 5 } }, "invalid_archive"],
    [{ archive: { sha256: "A".repeat(64), bytes: 5 } }, "invalid_archive"],
    [{ archive: { sha256: "a".repeat(64), bytes: 0 } }, "invalid_archive"],
    [{ archive: { sha256: "a".repeat(64), bytes: 1.5 } }, "invalid_archive"],
    [{ archive: { sha256: "a".repeat(64), bytes: "5" } }, "invalid_archive"],
    [{ grants: "feed.sessions" }, "invalid_fields"],
    [{ grants: [1] }, "invalid_fields"],
    [{ source: "https://example.org" }, "invalid_fields"],
    [{ min_macos: 15 }, "invalid_fields"],
    [{ author: {} }, "invalid_fields"],
    [{ system: true }, "system_not_allowed"],
    [{ description: "x".repeat(16_400) }, "manifest_too_large"],
  ];
  for (const [over, error] of rows) {
    const t = setup();
    const pulled = { n: 0 };
    const r = await publishNative(t, PUB, manifest("io.github.example.board", ARCHIVE, over), ARCHIVE, { pulled });
    nothingSpent(t, r, pulled, 400, error, JSON.stringify(over).slice(0, 80));
  }
  // the signature's shape: 64 bytes of unpadded base64url (86 characters), or it is not weighed at all
  for (const signature of [undefined, null, "", "short", "has space in it here", "x".repeat(85), "x".repeat(87), `${"x".repeat(84)}==`, 5]) {
    const t = setup();
    const pulled = { n: 0 };
    const r = await publishNative(t, PUB, manifest("io.github.example.board", ARCHIVE), ARCHIVE, { pulled, signature });
    nothingSpent(t, r, pulled, 400, "invalid_signature", `signature ${String(signature).slice(0, 20)}`);
  }
  // a manifest text over the 16 KB cap, even signed, and even when only its stored whitespace is over it (the text
  // is what is stored and served, not its re-serialization)
  for (const [text, why] of [
    [JSON.stringify({ ...manifest("io.github.example.board", ARCHIVE), owner: PUB, pad: " ".repeat(16_384) }), "content over the cap"],
    [`${JSON.stringify({ ...manifest("io.github.example.board", ARCHIVE), owner: PUB })}${" ".repeat(16_384)}`, "trailing whitespace over the cap"],
  ]) {
    const t = setup(), pulled = { n: 0 };
    const r = await publishNative(t, PUB, null, ARCHIVE, { pulled, text });
    nothingSpent(t, r, pulled, 400, "manifest_too_large", why);
  }
  for (const rawHeader of ["", "not base64 json", header([1]), header("x"), "A".repeat(49_152), "A".repeat(49_153)]) {
    const t = setup();
    const pulled = { n: 0 };
    const r = await publishNative(t, PUB, null, ARCHIVE, { pulled, rawHeader });
    const error = rawHeader.length > 49_152 ? "manifest_too_large" : "invalid_body";
    nothingSpent(t, r, pulled, 400, error, `header ${rawHeader.slice(0, 20)} (${rawHeader.length})`);
  }
  // a manifest near the 16 KB cap, with its quotes escaped inside the header JSON, still fits the header cap
  {
    const t = setup();
    const near = manifest("io.github.example.board", ARCHIVE, { description: "\"".repeat(7_800) });
    const text = JSON.stringify({ ...near, owner: PUB });
    assert.ok(text.length <= 16_384, `within the text cap: ${text.length}`);
    const sent = header({ manifest_text: text, signature: await signText(text) });
    assert.ok(sent.length > 32_768, `over the old header cap: ${sent.length}`);
    const r = await publishNative(t, PUB, near, ARCHIVE);
    assert.equal(r.status, 200, `near the cap: ${r.text.slice(0, 200)}`);
  }
});

test("native: owner, version and rate-limit rules hold as for every kind", async () => {
  const t = setup();
  await ok(t, "io.github.example.board");
  const a = Buffer.from("v2");
  const notOwner = await publishNative(t, OTHER, manifest("io.github.example.board", a, { version: "1.1.0" }), a);
  assert.equal(notOwner.status, 403);
  assert.equal(notOwner.json.error, "not_owner");
  const dupe = await publishNative(t, PUB, manifest("io.github.example.board", a), a);
  assert.equal(dupe.status, 409);
  assert.equal(dupe.json.error, "version_exists");
  t.kv.set(`rl:publish:${PUB}`, "20");
  const limited = await publishNative(t, PUB, manifest("io.github.example.board", a, { version: "1.2.0" }), a);
  assert.equal(limited.status, 429);
  assert.equal(t.bucket.puts.length, 1, "only the first publish reached R2");
});

test("browse: native rows only with native=1 or kind=native, with their bundle ids and size; other rows carry no new keys", async () => {
  const t = setup();
  const { a } = await ok(t, "io.github.example.board");
  assert.equal((await jsonPublish(t, "io.github.example.ext", "1.0.0")).status, 200);
  assert.equal((await jsonPublish(t, "io.github.example.kit", "1.0.0", { kind: "kit", preview: { pieces: [] } })).status, 200);
  const ids = (r) => r.json.packages.map((p) => `${p.id}:${p.kind}`).sort();
  assert.deepEqual(ids(await t.req("/packages")), ["io.github.example.ext:extension"]);
  assert.deepEqual(ids(await t.req("/packages?kits=1")), ["io.github.example.ext:extension", "io.github.example.kit:kit"]);
  assert.deepEqual(ids(await t.req("/packages?native=1")), ["io.github.example.board:native", "io.github.example.ext:extension"]);
  assert.deepEqual(ids(await t.req("/packages?kits=1&native=1")),
    ["io.github.example.board:native", "io.github.example.ext:extension", "io.github.example.kit:kit"]);
  assert.deepEqual(ids(await t.req("/packages?kind=native")), ["io.github.example.board:native"]);
  const page = await t.req("/packages?kits=1&native=1");
  const native = page.json.packages.find((p) => p.kind === "native");
  assert.equal(native.app_bundle_id, "io.github.example.board.App");
  assert.equal(native.appex_bundle_id, "io.github.example.board.App.ProsperUI");
  assert.equal(native.archive_bytes, a.length);
  for (const p of page.json.packages.filter((p) => p.kind !== "native")) {
    assert.deepEqual(Object.keys(p).filter((k) => /bundle|archive/.test(k)), [], `${p.id} payload unchanged`);
  }
  const d = await t.req("/packages/io.github.example.board");
  assert.equal(d.json.package.app_bundle_id, "io.github.example.board.App");
  assert.equal(d.json.package.archive_bytes, a.length);
  const e = await t.req("/packages/io.github.example.ext");
  assert.equal("app_bundle_id" in e.json.package, false);
  // the size follows the latest version
  const b = Buffer.from("a smaller second version");
  await publishNative(t, PUB, manifest("io.github.example.board", b, { version: "1.1.0" }), b);
  assert.equal((await t.req("/packages/io.github.example.board")).json.package.archive_bytes, b.length);
});

test("archive route: only native versions, never a yanked one, and a missing object is a 404", async () => {
  const t = setup();
  const { a } = await ok(t, "io.github.example.board");
  await jsonPublish(t, "io.github.example.ext", "1.0.0");
  assert.equal((await t.req("/archive/io.github.example.ext/1.0.0")).json.error, "not_found");
  assert.equal((await t.req("/archive/io.github.example.board/9.9.9")).status, 404);
  t.bucket.objects.delete(`native/${sha(a)}`);
  const missing = await t.req("/archive/io.github.example.board/1.0.0");
  assert.equal(missing.status, 404);
  assert.equal(missing.json.error, "artifact_missing");
  t.raw.prepare(`UPDATE packages SET status = 'yanked' WHERE id = ?`).run("io.github.example.board");
  assert.equal((await t.req("/archive/io.github.example.board/1.0.0")).status, 410);
  assert.equal((await t.req("/download/io.github.example.board/1.0.0")).status, 410);
});

test("migration 0013 is additive: an existing row keeps its values and reads NULL in every new column", async () => {
  const raw = new DatabaseSync(":memory:");
  // #2775: later migrations (0014_channel) come after it; this row judges 0013 on the schema before it.
  const all = readdirSync(MIGRATIONS).filter((n) => n.endsWith(".sql")).sort();
  const files = all.slice(0, all.indexOf("0013_market_native.sql") + 1);
  assert.equal(files.at(-1), "0013_market_native.sql");
  for (const f of files.slice(0, -1)) raw.exec(readFileSync(new URL(f, MIGRATIONS), "utf8"));
  raw.prepare(`INSERT INTO packages (id, owner_email, name, title, description, author, latest_version, created_at, updated_at)
               VALUES ('io.example.old', 'a@example.com', 'n', 't', 'd', 'a', '1.0.0', 1, 2)`).run();
  raw.prepare(`INSERT INTO package_versions (package_id, version, manifest, sha256, signature, size, artifact_key, published_at)
               VALUES ('io.example.old', '1.0.0', '{}', 'h', 's', 3, 'pkg:io.example.old:1.0.0', 1)`).run();
  const before = { ...raw.prepare(`SELECT * FROM packages`).get() };
  raw.exec(readFileSync(new URL(files.at(-1), MIGRATIONS), "utf8"));
  const after = { ...raw.prepare(`SELECT * FROM packages`).get() };
  assert.deepEqual({ ...after, app_bundle_id: undefined, appex_bundle_id: undefined }, { ...before, app_bundle_id: undefined, appex_bundle_id: undefined });
  assert.equal(after.app_bundle_id, null);
  assert.equal(after.appex_bundle_id, null);
  assert.equal(raw.prepare(`SELECT manifest_signature FROM package_versions`).get().manifest_signature, null);
  const sql = readFileSync(new URL(files.at(-1), MIGRATIONS), "utf8").replace(/--.*$/gm, "");
  assert.doesNotMatch(sql, /\b(DROP|RENAME|DELETE|UPDATE)\b/i, "additive only");
});
