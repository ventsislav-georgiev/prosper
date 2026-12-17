import { Hono } from "hono";
import type { Ctx, Env } from "./types";
import { signDetached } from "./jwt";
import { requireSession } from "./middleware";
import { hmacSha256Hex, intEnv, normalizeEmail, nowSec, sha256Hex, timingSafeEqual } from "./util";

/**
 * Extension marketplace. Authenticated publish + public browse/download, all on
 * the existing Worker. Artifact bytes live in KV; the searchable index and
 * signed metadata live in D1 (see migrations/0004_market.sql).
 *
 * Trust is split in two:
 *  - Integrity: sha256 of the gzipped tarball, recomputed by the app on download.
 *  - Authenticity: an Ed25519 detached signature over a canonical CLAIM that
 *    binds the bytes to (id, version, publisher). Signed here with
 *    SUPPORTER_SIGNING_JWK; verified offline by the app's embedded public key.
 *    Binding sha256 <-> (id, version) stops a bytes-under-the-wrong-listing swap.
 *
 * Publish trusts the client-parsed manifest (Option B in the plan): the app
 * already parsed the TOML locally, so it sends the manifest as JSON and the
 * tarball as base64. The server treats the tarball as opaque and signs its bytes.
 *
 * #2634: kind "native" (an extension app) is published on its own route, its archive streamed into R2
 * (MARKET_ARCHIVES, keyed by sha256, see migrations/0013_market_native.sql) and streamed back from /archive.
 * #2656: only the build pipeline publishes it (MARKET_BUILD_TOKEN), with a manifest text signed by the market build
 * key (MARKET_BUILD_PUBKEY), stored and served verbatim (docs/extension-api-v2.md section 7).
 */
const market = new Hono<Env>();

/** The exact message the signature covers. Reproduced byte-for-byte in the app
 *  (RemoteInstaller.marketClaimMessage). Newline-delimited to avoid any
 *  cross-language JSON canonicalization ambiguity. `publisher_email` is the
 *  masked publisherValue since #1138 (the app treats it as an opaque string);
 *  rows signed before that carry the e-mail (see download). */
function claimMessage(p: {
  id: string;
  version: string;
  sha256: string;
  publisher_email: string;
  published_at: number;
}): string {
  return [
    "prosper-market-v1",
    p.id,
    p.version,
    p.sha256,
    p.publisher_email,
    String(p.published_at),
  ].join("\n");
}

/** #1138: the publisher value the claim and the download carry instead of the
 *  e-mail. "pub_" + 16 hex of HMAC-SHA256 over the lower-cased e-mail, keyed by
 *  the signing key's private part under its own label: stable per publisher, and
 *  guessing an address does not reproduce it without the server's key. */
async function publisherValue(jwkStr: string, email: string): Promise<string> {
  const d = (JSON.parse(jwkStr) as JsonWebKey).d;
  if (!d) throw new Error("SUPPORTER_SIGNING_JWK has no private part");
  const mac = await hmacSha256Hex(`prosper-market-publisher-v1:${d}`, normalizeEmail(email));
  return `pub_${mac.slice(0, 16)}`;
}

/** Ed25519 check of a detached base64url signature with the signing key's public part. */
async function verifyClaim(jwkStr: string, message: string, sigB64url: string): Promise<boolean> {
  const { kty, crv, x } = JSON.parse(jwkStr) as JsonWebKey;
  const key = await crypto.subtle.importKey("jwk", { kty, crv, x }, { name: "Ed25519" }, false, ["verify"]);
  const sig = b64ToBytes(sigB64url.replace(/-/g, "+").replace(/_/g, "/"));
  return crypto.subtle.verify("Ed25519", key, sig, new TextEncoder().encode(message));
}

type ManifestInput = {
  id?: string;
  name?: string;
  title?: string;
  description?: string;
  version?: string;
  author?: string;
  icon?: string | null;
  license?: string | null;
  system?: boolean;
};

const ID_RE = /^[a-z0-9]+(\.[a-z0-9-]+)+$/i; // reverse-DNS-ish
const MAX_ID_LEN = 128; // the app refuses a longer id at install
const MAX_MANIFEST_LEN = 16_384; // same 16 KB bound as the preview: one row, one browse payload
const RESERVED_PREFIX = "com.prosper."; // the ids of the extensions built into Prosper
const SEMVER_RE = /^\d+\.\d+\.\d+([-+].+)?$/;

/** Decode a base64 string to bytes (Workers has atob). */
function b64ToBytes(b64: string): Uint8Array {
  const bin = atob(b64);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

// Worst case of the two capped text fields (manifest and preview, 16384 UTF-16 units each) in the
// request JSON: a unit may be written as a six-byte \uXXXX escape, which is longer than its UTF-8 form.
const BODY_TEXT_BYTES = 2 * 6 * 16_384;
// The JSON's own braces, keys, quotes and whitespace around the blob, manifest and preview.
const BODY_FRAMING_BYTES = 4096;

// POST /market/publish — create a package or push a new version.
async function publish(c: Ctx) {
  const email = c.get("email");
  // #2541: packed caps per kind. Extensions and themes stay at 256 KB; a kit (the agent kit packs to ~237 KB)
  // gets its own, default 512 KB (CPU-bound choice, see KIT_UNPACKED_MAX).
  const extMax = intEnv(c.env.MARKET_MAX_BYTES, 262_144);
  const kitMax = intEnv(c.env.MARKET_KIT_MAX_BYTES, 524_288);
  // The kind is a body field, known only once the body is parsed: the body read is bounded by the larger cap,
  // and a refusal here names that one. The kind's own cap applies below, before the blob is decoded or inflated.
  const readMax = Math.max(extMax, kitMax);
  // R1248-7: bound the whole body before it is parsed; a refusal costs no D1, KV or rate-limit unit.
  const bound = Math.ceil(readMax * 4 / 3) + 16 + BODY_TEXT_BYTES + BODY_FRAMING_BYTES;
  const declared = c.req.header("content-length");
  // A Content-Length that is not plain digits counts as absent; the capped read below decides.
  if (declared !== undefined && /^\d{1,15}$/.test(declared) && Number(declared) > bound) {
    return c.json({ error: "too_large", max: String(readMax) }, 413);
  }
  const text = await readCapped(c.req.raw.body, bound);
  if (text === "too_large") return c.json({ error: "too_large", max: String(readMax) }, 413);
  let body: { manifest?: ManifestInput; blob?: string; kind?: string; preview?: unknown } | null;
  try {
    body = JSON.parse(text);
  } catch {
    body = null;
  }
  if (!body || !body.manifest || typeof body.blob !== "string") {
    return c.json({ error: "invalid_body" }, 400);
  }

  // Category + look-and-feel preview are client-computed (the app already parsed
  // the manifest + theme.json). The server treats both as opaque metadata.
  // #2634: a native app is published with its archive streamed (POST /publish/native), never as a base64 blob here.
  // Refused rather than read as an extension, so a native manifest can never land as an extension listing.
  if (body.kind === "native") return c.json({ error: "native_publish_route" }, 400);
  const kind = body.kind === "theme" || body.kind === "kit" ? body.kind : "extension";
  // A kit is listed by its preview; refuse before any D1/KV work.
  if (kind === "kit" && (typeof body.preview !== "object" || body.preview === null || Array.isArray(body.preview))) {
    return c.json({ error: "kit_preview_missing" }, 400);
  }
  const isKit = kind === "kit";
  const max = isKit ? kitMax : extMax;
  // A kit inflates up to the app's Marketplace kit cap (KitStore.marketByteCap, #2534): a larger tree could never
  // install. Everything else keeps 8x its packed cap.
  const unpackedMax = isKit ? KIT_UNPACKED_MAX : max * UNPACK_FACTOR;
  const noun = isKit ? "kit" : "extension";
  const preview = body.preview != null ? JSON.stringify(body.preview) : null;
  // Preview is shown to every browser pre-install — cap it so a publish can't
  // bloat the row / browse payload. 16 KB fits many themes' flat color maps.
  if (preview != null && preview.length > 16_384) {
    return c.json({ error: "preview_too_large", max: "16384" }, 413);
  }

  const m = body.manifest;
  // A non-string id or version reads as empty, so it is refused below as invalid_id / invalid_version.
  const id = typeof m.id === "string" ? m.id.trim() : "";
  const version = typeof m.version === "string" ? m.version.trim() : "";
  if (id.length > MAX_ID_LEN || !ID_RE.test(id)) return c.json({ error: "invalid_id" }, 400);
  // ID_RE allows ASCII only, so toLowerCase is the plain ASCII fold. Refused for every publisher.
  // The exact id "com.prosper" is reserved too (the appended dot makes it match the prefix).
  if ((id.toLowerCase() + ".").startsWith(RESERVED_PREFIX)) return c.json({ error: "reserved_id" }, 400);
  if (!SEMVER_RE.test(version)) return c.json({ error: "invalid_version" }, 400);
  // Required fields are non-empty strings; the optional ones are strings or absent. Anything else cannot be bound to the row.
  const str = (v: unknown) => typeof v === "string" && v !== "";
  if (!str(m.title) || !str(m.name) || !str(m.author)) return c.json({ error: "missing_fields" }, 400);
  for (const v of [m.description, m.icon, m.license]) {
    if (v != null && typeof v !== "string") return c.json({ error: "invalid_fields" }, 400);
  }
  // A published extension can never claim to be a bundled system one.
  if (m.system === true) return c.json({ error: "system_not_allowed" }, 400);
  // The whole manifest JSON is stored and its text fields reach the browse payload: bound it (UTF-16 units, as the preview cap).
  if (JSON.stringify(m).length > MAX_MANIFEST_LEN) return c.json({ error: "manifest_too_large" }, 400);

  // Bound the encoded string before atob so an oversized blob can't force a large
  // allocation ahead of the byte-length check (base64 expands ~4/3 over raw).
  if (body.blob.length > Math.ceil(max * 4 / 3) + 16) {
    return c.json({ error: "too_large", max: String(max) }, 413);
  }
  let bytes: Uint8Array;
  try {
    bytes = b64ToBytes(body.blob);
  } catch {
    return c.json({ error: "invalid_body" }, 400); // not valid base64
  }
  if (bytes.length === 0) return c.json({ error: "empty_artifact" }, 400);
  // max as a string: the app decodes error bodies as [String: String] (MarketClient.errorText).
  if (bytes.length > max) return c.json({ error: "too_large", max: String(max) }, 413);
  // gzip magic — the app uploads a .tar.gz.
  if (bytes[0] !== 0x1f || bytes[1] !== 0x8b) {
    return c.json({ error: "not_gzip" }, 400);
  }
  // #1140: what a publish makes public. Older Prosper builds pack hidden members
  // (.DS_Store, AppleDouble "._x", tool state folders) and the account's user and
  // group name; refuse before any D1 or KV access. Bodies carry strings only: the
  // app decodes them as [String: String] and shows "error" as is.
  const un = await gunzipPadded(bytes, unpackedMax);
  const tar = typeof un === "string" ? un : un.tar;
  if (typeof un !== "string") bytes = un.gz; // stored, hashed and served: exactly the gzip stream
  if (tar === "too_large") {
    return c.json({ error: `The ${noun} is too large to publish once unpacked (${Math.floor(unpackedMax / 1024)} KB max).` }, 413);
  }
  const members = tar === "bad" ? null : tarMembers(tar);
  if (members === "too_many") {
    return c.json({ error: `The ${noun} has too many files to publish (${MAX_MEMBERS} max).` }, 400);
  }
  if (!members) return c.json({ error: "not_gzip" }, 400); // the app shows "wasn't a valid .tar.gz"
  const hidden = members.names.filter(isHiddenPath);
  if (hidden.length > 0) {
    const shown = hidden.slice(0, 10).map(showName).join(", ");
    const more = hidden.length > 10 ? ` (+${hidden.length - 10} more)` : "";
    return c.json({ error: `Hidden files can't be published: ${shown}${more}. Update Prosper and publish again.` }, 400);
  }
  if (members.owner) {
    return c.json({ error: "The archive carries the account's user or group name. Update Prosper and publish again." }, 400);
  }

  // Ownership: first publisher owns the id; only they may push more versions.
  const existing = await c.env.DB.prepare(
    `SELECT owner_email, kind FROM packages WHERE id = ?1`,
  )
    .bind(id)
    .first<{ owner_email: string; kind: string }>();
  if (existing && existing.owner_email !== email) {
    return c.json({ error: "not_owner" }, 403);
  }
  // A kit is never swapped with another kind: apps that installed the extension would auto-update into a kit artifact.
  // Same SELECT as the owner check, so no extra D1 statement. theme <-> extension stays allowed.
  // #2634: a native listing is never swapped with any other kind either (kindChanges).
  if (existing && kindChanges(existing.kind, kind)) return c.json({ error: "kind_change" }, 409);

  // Versions are immutable once published.
  const dupe = await c.env.DB.prepare(
    `SELECT 1 FROM package_versions WHERE package_id = ?1 AND version = ?2`,
  )
    .bind(id, version)
    .first();
  if (dupe) return c.json({ error: "version_exists" }, 409);

  // Light publish rate limit: 20 publishes / hour per email.
  const rlKey = `rl:publish:${email}`;
  const count = parseInt((await c.env.KV.get(rlKey)) ?? "0", 10);
  if (count >= 20) return c.json({ error: "rate_limited" }, 429);
  await c.env.KV.put(rlKey, String(count + 1), { expirationTtl: 3600 });

  const now = nowSec();
  const sha = await sha256HexBytes(bytes);
  const publisher = await publisherValue(c.env.SUPPORTER_SIGNING_JWK, email);
  const signature = await signDetached(
    c.env.SUPPORTER_SIGNING_JWK,
    claimMessage({ id, version, sha256: sha, publisher_email: publisher, published_at: now }),
  );
  const artifactKey = `pkg:${id}:${version}`;

  await c.env.KV.put(artifactKey, bytes);
  // Both rows must land together: if the version insert committed but the
  // packages upsert didn't, the version row would block re-publish (version_exists)
  // while latest_version stayed stale — locking the owner out of that version.
  // DB.batch() runs them in one transaction (all-or-nothing). KV is put first and
  // is idempotent on retry, so an orphaned blob (no DB row) is invisible + harmless.
  await c.env.DB.batch([
    c.env.DB.prepare(
      `INSERT INTO package_versions
         (package_id, version, manifest, sha256, signature, size, artifact_key, published_at, publisher)
       VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)`,
    ).bind(id, version, JSON.stringify(m), sha, signature, bytes.length, artifactKey, now, publisher),
    c.env.DB.prepare(
      `INSERT INTO packages
         (id, owner_email, name, title, description, author, icon, license,
          latest_version, downloads, status, created_at, updated_at, kind, preview)
       VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, 0, 'active', ?10, ?10, ?11, ?12)
       ON CONFLICT(id) DO UPDATE SET
         name = ?3, title = ?4, description = ?5, author = ?6, icon = ?7,
         license = ?8, latest_version = ?9, status = 'active', updated_at = ?10,
         kind = ?11, preview = ?12`,
    ).bind(
      id, email, m.name, m.title, m.description ?? "", m.author,
      m.icon ?? null, m.license ?? null, version, now, kind, preview,
    ),
  ]);

  return c.json({ ok: true, id, version, sha256: sha, kind });
}

/** #2634: a kind never changes once published. A kit or a native app is never swapped with any other kind (an app
 *  that installed one would auto-update into another kind's artifact); theme <-> extension stays allowed. */
function kindChanges(from: string, to: string): boolean {
  return from !== to && (from === "kit" || to === "kit" || from === "native" || to === "native");
}

// --- #2634: kind "native" (docs/extension-api-v2.md section 7, "Marketplace-delivered apps") ---

/** 64 MiB unless MARKET_NATIVE_MAX_BYTES says otherwise. */
const NATIVE_MAX_BYTES = 67_108_864;
/** Prosper's own namespace: no listing id and no bundle id may sit in it (section 7: the peer check's identifier is
 *  what separates one extension, all signed under Prosper's team, from Prosper itself). */
const PROSPER_NAMESPACE = "eu.illegible.prosper";
/** Reverse-DNS: two or more dot-separated runs of ASCII letters, digits and '-'. */
const BUNDLE_ID_RE = /^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$/;
const MAX_BUNDLE_ID_LEN = 128;
const SHA256_RE = /^[0-9a-f]{64}$/;
/** The manifest signature as it is carried: an Ed25519 signature (64 bytes) in unpadded base64url. */
const SIGNATURE_RE = /^[A-Za-z0-9_-]{86}$/;
/** The X-Market-Manifest header (base64url JSON): bounded before it is decoded. The 16 KB manifest text at most
 *  doubles as a JSON string (a valid JSON text holds no raw control character but \t, \n and \r, each escaped to
 *  two), plus the signature and framing, in base64: 4/3 x (2 x 16384 + 256) is under 48 KiB. */
const MAX_NATIVE_HEADER = 49_152;

/** #2656: the build pipeline's bearer token (MARKET_BUILD_TOKEN). Unset or empty is closed. Both sides are hashed
 *  first, so the compare runs over two equal-length digests and its time says nothing about the token. */
async function buildTokenOk(expected: string | undefined, authorization: string | undefined): Promise<boolean> {
  if (!expected) return false;
  const given = authorization?.startsWith("Bearer ") ? authorization.slice(7) : "";
  return timingSafeEqual(await sha256Hex(given), await sha256Hex(expected));
}

/** #2656: MARKET_BUILD_PUBKEY, the market build key's raw 32-byte Ed25519 public key in base64url, as a verify key.
 *  Null when it is unset or is not 32 bytes of base64url: native publishing is then closed. */
async function buildKey(raw: string | undefined): Promise<CryptoKey | null> {
  // 43 base64url characters are exactly 32 bytes; importKey refuses a point that is not a key.
  if (!raw || !/^[A-Za-z0-9_-]{43}$/.test(raw)) return null;
  try {
    const bytes = b64ToBytes(raw.replace(/-/g, "+").replace(/_/g, "/"));
    return await crypto.subtle.importKey("raw", bytes, { name: "Ed25519" }, false, ["verify"]);
  } catch {
    return null;
  }
}

/** A native publish's owner (the manifest's "owner", the author's email) must be in MARKET_NATIVE_PUBLISHERS
 *  (comma-separated, trimmed, case-insensitive). Unset or empty closes native publishing to every author: only
 *  allowlisted authors' builds are signed and published by the pipeline (OQ-255). */
function nativePublisherAllowed(list: string | undefined, email: string): boolean {
  const who = normalizeEmail(email);
  if (!who) return false;
  return (list ?? "").split(",").some((entry) => normalizeEmail(entry) === who);
}

const inProsperNamespace = (id: string) => {
  const l = id.toLowerCase();
  return l === PROSPER_NAMESPACE || l.startsWith(`${PROSPER_NAMESPACE}.`);
};

type NativeOk = {
  id: string;
  version: string;
  title: string;
  app: string;
  appex: string | null;
  sha: string;
  bytes: number;
  owner: string;
  manifest: Record<string, unknown>;
};
type NativeRefusal = { refusal: { error: string; max?: string }; status: 400 | 413 };

/** The section 7 manifest, field by field. Nothing here touches D1, KV, R2 or the body. */
function checkNativeManifest(raw: unknown, cap: number): NativeOk | NativeRefusal {
  const no = (error: string, status: 400 | 413 = 400, max?: string): NativeRefusal =>
    ({ refusal: max === undefined ? { error } : { error, max }, status });
  if (typeof raw !== "object" || raw === null || Array.isArray(raw)) return no("invalid_body");
  const m = raw as Record<string, unknown>;
  if (m.kind !== "native") return no("invalid_kind");
  const id = typeof m.id === "string" ? m.id.trim() : "";
  const version = typeof m.version === "string" ? m.version.trim() : "";
  if (id.length > MAX_ID_LEN || !ID_RE.test(id)) return no("invalid_id");
  if ((id.toLowerCase() + ".").startsWith(RESERVED_PREFIX) || inProsperNamespace(id)) return no("reserved_id");
  if (!SEMVER_RE.test(version)) return no("invalid_version");
  if (typeof m.title !== "string" || m.title === "") return no("missing_fields");
  const bundle = (v: unknown) => typeof v === "string" && v.length <= MAX_BUNDLE_ID_LEN && BUNDLE_ID_RE.test(v);
  if (!bundle(m.app_bundle_id)) return no("invalid_bundle_id");
  // Absent (or null) for an own-windows-only extension; otherwise held to the same rule.
  if (m.appex_bundle_id != null && !bundle(m.appex_bundle_id)) return no("invalid_bundle_id");
  const app = m.app_bundle_id as string;
  const appex = (m.appex_bundle_id ?? null) as string | null;
  if (inProsperNamespace(app) || (appex !== null && inProsperNamespace(appex))) return no("reserved_bundle_id");
  // One listing's app and appex are two code identities: one id cannot name both.
  if (appex !== null && appex.toLowerCase() === app.toLowerCase()) return no("invalid_bundle_id");
  for (const k of ["name", "description", "author", "icon", "license", "min_macos", "min_prosper"]) {
    if (m[k] != null && typeof m[k] !== "string") return no("invalid_fields");
  }
  if (m.grants != null && !(Array.isArray(m.grants) && m.grants.every((g) => typeof g === "string"))) {
    return no("invalid_fields");
  }
  if (m.source != null && (typeof m.source !== "object" || Array.isArray(m.source))) return no("invalid_fields");
  if (m.system === true) return no("system_not_allowed");
  const archive = m.archive as { sha256?: unknown; bytes?: unknown } | null | undefined;
  if (typeof archive !== "object" || archive === null || Array.isArray(archive)) return no("invalid_archive");
  const sha = archive.sha256;
  const bytes = archive.bytes;
  if (typeof sha !== "string" || !SHA256_RE.test(sha)) return no("invalid_archive");
  if (typeof bytes !== "number" || !Number.isSafeInteger(bytes) || bytes < 1) return no("invalid_archive");
  // The cap, from the manifest alone: before the body is touched.
  if (bytes > cap) return no("too_large", 413, String(cap));
  if (JSON.stringify(m).length > MAX_MANIFEST_LEN) return no("manifest_too_large");
  // Missing or not a string reads as "": never on the allowlist, so it is refused as native_publish_closed.
  const owner = typeof m.owner === "string" ? m.owner : "";
  return { id, version, title: m.title, app, appex, sha, bytes, owner, manifest: m };
}

/** Streams `body` into R2 under `key`: never held in memory whole. Each chunk is counted and hashed on its way
 *  (crypto.DigestStream), and R2 itself refuses the write unless the bytes hash to `sha` (the put's sha256 option),
 *  so a mismatched upload never replaces what the key holds. The answer is this Worker's own count and hash. */
async function storeArchive(
  bucket: R2Bucket,
  key: string,
  body: ReadableStream<Uint8Array>,
  bytes: number,
  sha: string,
): Promise<"ok" | "size_mismatch" | "sha256_mismatch" | "storage_failed"> {
  const digest = new crypto.DigestStream("SHA-256");
  const hasher = digest.getWriter();
  let seen = 0;
  let over = false;
  let ended = false;
  const meter = new TransformStream<Uint8Array, Uint8Array>({
    async transform(chunk, ctl) {
      seen += chunk.byteLength;
      if (seen > bytes) {
        over = true;
        throw new Error("the archive is longer than declared");
      }
      await hasher.write(chunk);
      ctl.enqueue(chunk);
    },
    flush() {
      ended = true;
    },
  });
  let putFailed = false;
  try {
    await bucket.put(key, body.pipeThrough(meter).pipeThrough(new FixedLengthStream(bytes)), {
      sha256: sha,
      httpMetadata: { contentType: "application/zip" },
    });
  } catch {
    putFailed = true;
  }
  if (over || (ended && seen !== bytes)) {
    hasher.abort().catch(() => {});
    return "size_mismatch";
  }
  if (!ended) {
    hasher.abort().catch(() => {});
    return "storage_failed"; // the store stopped reading before the body ended
  }
  await hasher.close();
  if (hexBytes(await digest.digest) !== sha) return "sha256_mismatch";
  return putFailed ? "storage_failed" : "ok";
}

// POST /market/publish/native — the build pipeline publishes a native app it built and signed (section 7, route 1).
// Authorization: Bearer <MARKET_BUILD_TOKEN>. The X-Market-Manifest header is base64url JSON
// {"manifest_text": "<the manifest JSON, as a string>", "signature": "<base64url Ed25519>"}: the signature is the
// market build key's over the exact UTF-8 bytes of manifest_text. The body is the archive itself, streamed to R2.
async function publishNative(c: Ctx) {
  // First: before the header is decoded, the body is read, or anything touches D1, R2 or KV.
  if (!(await buildTokenOk(c.env.MARKET_BUILD_TOKEN, c.req.header("authorization")))) {
    return c.json({ error: "unauthorized" }, 401);
  }
  const key = await buildKey(c.env.MARKET_BUILD_PUBKEY);
  if (!key) return c.json({ error: "native_publish_unconfigured" }, 503);
  const cap = intEnv(c.env.MARKET_NATIVE_MAX_BYTES, NATIVE_MAX_BYTES);
  const header = c.req.header("x-market-manifest") ?? "";
  if (header.length > MAX_NATIVE_HEADER) return c.json({ error: "manifest_too_large" }, 400);
  let parsed: unknown = null;
  try {
    parsed = JSON.parse(utf8.decode(b64ToBytes(header.replace(/-/g, "+").replace(/_/g, "/"))));
  } catch {
    parsed = null;
  }
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
    return c.json({ error: "invalid_body" }, 400);
  }
  const envelope = parsed as { manifest_text?: unknown; signature?: unknown };
  const text = envelope.manifest_text;
  if (typeof text !== "string") return c.json({ error: "invalid_body" }, 400);
  if (text.length > MAX_MANIFEST_LEN) return c.json({ error: "manifest_too_large" }, 400);
  const signed = new TextEncoder().encode(text);
  // A lone surrogate has no UTF-8 form: the bytes verified would not be the text stored and served.
  if (utf8.decode(signed) !== text) return c.json({ error: "invalid_body" }, 400);
  if (typeof envelope.signature !== "string" || !SIGNATURE_RE.test(envelope.signature)) {
    return c.json({ error: "invalid_signature" }, 400);
  }
  const sig = b64ToBytes(envelope.signature.replace(/-/g, "+").replace(/_/g, "/"));
  if (!(await crypto.subtle.verify("Ed25519", key, sig, signed))) {
    return c.json({ error: "manifest_signature_invalid" }, 403);
  }
  let manifestJson: unknown = null;
  try {
    manifestJson = JSON.parse(text);
  } catch {
    manifestJson = null;
  }
  const m = checkNativeManifest(manifestJson, cap);
  if ("refusal" in m) return c.json(m.refusal, m.status);
  if (!nativePublisherAllowed(c.env.MARKET_NATIVE_PUBLISHERS, m.owner)) {
    return c.json({ error: "native_publish_closed" }, 403);
  }
  const owner = normalizeEmail(m.owner);
  // The cap again, from the declared length: all before one byte of the body is read, stored or charged.
  const declared = c.req.header("content-length");
  if (declared === undefined || !/^\d{1,15}$/.test(declared)) return c.json({ error: "length_required" }, 411);
  if (Number(declared) > cap) return c.json({ error: "too_large", max: String(cap) }, 413);
  if (Number(declared) !== m.bytes) return c.json({ error: "size_mismatch" }, 400);
  const stream = c.req.raw.body;
  if (!stream) return c.json({ error: "empty_artifact" }, 400);

  const existing = await c.env.DB.prepare(
    `SELECT owner_email, kind, app_bundle_id, appex_bundle_id FROM packages WHERE id = ?1`,
  )
    .bind(m.id)
    .first<{ owner_email: string; kind: string; app_bundle_id: string | null; appex_bundle_id: string | null }>();
  // One owner per listing: a new version of an existing listing must name the same author.
  if (existing && normalizeEmail(existing.owner_email) !== owner) return c.json({ error: "not_owner" }, 403);
  if (existing && kindChanges(existing.kind, "native")) return c.json({ error: "kind_change" }, 409);
  // A listing's code identities are fixed at its first publish: the installed app and its grants are bound to them.
  if (existing && (existing.app_bundle_id !== m.app || existing.appex_bundle_id !== m.appex)) {
    return c.json({ error: "bundle_id_change" }, 409);
  }
  // Unique across every listing (any status, any kind), both columns against both ids, case-folded.
  // shortcut: this app-id vs appex-id cross-column lookup is not atomic against a concurrent publish (the lower()
  // UNIQUE indexes cover only the same-column case). Acceptable while only the allowlisted pipeline publishes
  // (MARKET_NATIVE_PUBLISHERS); if publishers multiply, upgrade to a single bundle-id claims table with a unique index.
  const taken = await c.env.DB.prepare(
    `SELECT id FROM packages
     WHERE id != ?1 AND (lower(app_bundle_id) IN (?2, ?3) OR lower(appex_bundle_id) IN (?2, ?3)) LIMIT 1`,
  )
    .bind(m.id, m.app.toLowerCase(), (m.appex ?? m.app).toLowerCase())
    .first();
  if (taken) return c.json({ error: "bundle_id_taken" }, 409);
  const dupe = await c.env.DB.prepare(
    `SELECT 1 FROM package_versions WHERE package_id = ?1 AND version = ?2`,
  )
    .bind(m.id, m.version)
    .first();
  if (dupe) return c.json({ error: "version_exists" }, 409);

  // The same publish rate limit as every kind.
  const rlKey = `rl:publish:${owner}`;
  const count = parseInt((await c.env.KV.get(rlKey)) ?? "0", 10);
  if (count >= 20) return c.json({ error: "rate_limited" }, 429);
  await c.env.KV.put(rlKey, String(count + 1), { expirationTtl: 3600 });

  // Keyed by content: two versions with the same bytes share one object.
  const artifactKey = `native/${m.sha}`;
  const stored = await storeArchive(c.env.MARKET_ARCHIVES, artifactKey, stream, m.bytes, m.sha);
  if (stored === "storage_failed") return c.json({ error: "storage_failed" }, 502);
  if (stored !== "ok") return c.json({ error: stored }, 400);

  const now = nowSec();
  const publisher = await publisherValue(c.env.SUPPORTER_SIGNING_JWK, owner);
  const signature = await signDetached(
    c.env.SUPPORTER_SIGNING_JWK,
    claimMessage({ id: m.id, version: m.version, sha256: m.sha, publisher_email: publisher, published_at: now }),
  );
  const mf = m.manifest;
  const opt = (k: string) => (typeof mf[k] === "string" ? (mf[k] as string) : null);
  // As publish: both rows in one transaction. The archive is put first; an orphaned object is unreachable.
  await c.env.DB.batch([
    c.env.DB.prepare(
      `INSERT INTO package_versions
         (package_id, version, manifest, sha256, signature, size, artifact_key, published_at, publisher, manifest_signature)
       VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)`,
    ).bind(m.id, m.version, text, m.sha, signature, m.bytes, artifactKey, now, publisher, envelope.signature),
    c.env.DB.prepare(
      `INSERT INTO packages
         (id, owner_email, name, title, description, author, icon, license,
          latest_version, downloads, status, created_at, updated_at, kind, preview, app_bundle_id, appex_bundle_id)
       VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, 0, 'active', ?10, ?10, 'native', NULL, ?11, ?12)
       ON CONFLICT(id) DO UPDATE SET
         name = ?3, title = ?4, description = ?5, author = ?6, icon = ?7,
         license = ?8, latest_version = ?9, status = 'active', updated_at = ?10`,
    ).bind(
      m.id, owner, opt("name") ?? m.title, m.title, opt("description") ?? "", opt("author") ?? "",
      opt("icon"), opt("license"), m.version, now, m.app, m.appex,
    ),
  ]);

  return c.json({ ok: true, id: m.id, version: m.version, sha256: m.sha, kind: "native" });
}

// GET /market/archive/:id/:version — a native version's archive, streamed from R2 as stored.
async function archive(c: Ctx) {
  const row = await c.env.DB.prepare(
    `SELECT v.sha256, v.size, v.artifact_key, p.status, p.kind
     FROM package_versions v JOIN packages p ON p.id = v.package_id
     WHERE v.package_id = ?1 AND v.version = ?2`,
  )
    .bind(c.req.param("id"), c.req.param("version"))
    .first<{ sha256: string; size: number; artifact_key: string; status: string; kind: string }>();
  if (!row || row.kind !== "native") return c.json({ error: "not_found" }, 404);
  if (row.status !== "active") return c.json({ error: "yanked" }, 410);
  const obj = await c.env.MARKET_ARCHIVES.get(row.artifact_key);
  if (!obj) return c.json({ error: "artifact_missing" }, 404);
  return new Response(obj.body, {
    headers: {
      "Content-Type": "application/zip",
      "Content-Length": String(row.size),
      "X-Archive-SHA256": row.sha256,
      // Publisher bytes served from our domain: always a download, never sniffed or rendered (QA q1658 n1).
      "Content-Disposition": 'attachment; filename="extension.zip"',
      "X-Content-Type-Options": "nosniff",
    },
  });
}

// GET /market/index — one call the app makes to learn every package's latest
// version (drives auto-update for prosper://market/<id> extensions).
async function index(c: Ctx) {
  const rows = await c.env.DB.prepare(
    `SELECT id, latest_version FROM packages WHERE status = 'active'`,
  ).all<{ id: string; latest_version: string }>();
  return c.json({ packages: rows.results });
}

// GET /market/packages?q=&sort=&cursor=&kind=&kits= — browse/search. `kind` filters to
// 'theme', 'extension' or 'kit'. Without a kind, kits are hidden unless kits=1, so
// released apps (which cannot decode a kit preview) never get a kit row.
async function listPackages(c: Ctx) {
  const q = (c.req.query("q") ?? "").trim();
  const sort = c.req.query("sort") === "downloads" ? "downloads" : "updated_at";
  const kind = c.req.query("kind");
  const limit = Math.min(intEnv(c.req.query("limit"), 50), 100);
  const offset = Math.max(intEnv(c.req.query("cursor"), 0), 0);

  const cols = `id, title, description, author, icon, license, latest_version, downloads, updated_at, kind, preview, ${NATIVE_COLS}`;
  const where: string[] = ["status = 'active'"];
  const binds: unknown[] = [];
  if (q) {
    binds.push(`%${q}%`);
    where.push(`(title LIKE ?${binds.length} OR description LIKE ?${binds.length} OR author LIKE ?${binds.length} OR id LIKE ?${binds.length})`);
  }
  if (kind === "theme" || kind === "extension" || kind === "kit" || kind === "native") {
    binds.push(kind);
    where.push(`kind = ?${binds.length}`);
  } else {
    // #2634: native rows are listed only to a build that asks for them (native=1), as kits are (kits=1).
    const shown = ["'theme'", "'extension'"];
    if (c.req.query("kits") === "1") shown.push("'kit'");
    if (c.req.query("native") === "1") shown.push("'native'");
    where.push(`kind IN (${shown.join(", ")})`);
  }
  binds.push(limit, offset);
  const stmt = c.env.DB.prepare(
    `SELECT ${cols} FROM packages WHERE ${where.join(" AND ")}
     ORDER BY ${sort} DESC LIMIT ?${binds.length - 1} OFFSET ?${binds.length}`,
  ).bind(...binds);

  const rows = await stmt.all();
  const results = (rows.results ?? []).map((r) => nativeFields(decodePreview(r as Record<string, unknown>)));
  const nextCursor = results.length === limit ? offset + limit : null;
  return c.json({ packages: results, cursor: nextCursor });
}

/** #2634: a native listing's code identities and its latest archive size. Selected for every row; nativeFields
 *  drops them from the rows of the other kinds, whose payload stays as it was. */
const NATIVE_COLS = `app_bundle_id, appex_bundle_id,
  CASE WHEN kind = 'native' THEN (SELECT v.size FROM package_versions v
    WHERE v.package_id = packages.id AND v.version = packages.latest_version) END AS archive_bytes`;

function nativeFields<T extends Record<string, unknown>>(row: T): T {
  if (row.kind !== "native") {
    delete row.app_bundle_id;
    delete row.appex_bundle_id;
    delete row.archive_bytes;
  }
  return row;
}

/** Parse the stored preview JSON string back into an object for the client. */
function decodePreview<T extends { preview?: unknown }>(row: T): T {
  if (typeof row.preview === "string") {
    try { row.preview = JSON.parse(row.preview); } catch { row.preview = null; }
  }
  return row;
}

// GET /market/packages/:id — detail + version history.
async function packageDetail(c: Ctx) {
  const id = c.req.param("id");
  // NB: owner_email is intentionally NOT selected — it's the publisher's supporter
  // email (PII). No public route returns it (#1138): download answers the masked
  // publisherValue the claim is signed over.
  const pkg = await c.env.DB.prepare(
    `SELECT id, name, title, description, author, icon, license,
            latest_version, downloads, status, created_at, updated_at, kind, preview, ${NATIVE_COLS}
     FROM packages WHERE id = ?1`,
  )
    .bind(id)
    .first<Record<string, unknown>>();
  if (!pkg) return c.json({ error: "not_found" }, 404);
  nativeFields(decodePreview(pkg));
  const versions = await c.env.DB.prepare(
    `SELECT version, sha256, size, published_at FROM package_versions
     WHERE package_id = ?1 ORDER BY published_at DESC`,
  )
    .bind(id)
    .all();
  return c.json({ package: pkg, versions: versions.results });
}

// GET /market/download/:id/:version — artifact bytes (base64) + signed claim.
async function download(c: Ctx) {
  const id = c.req.param("id");
  const version = c.req.param("version");

  const row = await c.env.DB.prepare(
    `SELECT v.sha256, v.signature, v.size, v.artifact_key, v.published_at, v.publisher, p.owner_email, p.status,
            p.kind, v.manifest, v.manifest_signature
     FROM package_versions v JOIN packages p ON p.id = v.package_id
     WHERE v.package_id = ?1 AND v.version = ?2`,
  )
    .bind(id, version)
    .first<{
      sha256: string;
      signature: string;
      size: number;
      artifact_key: string;
      published_at: number;
      publisher: string | null;
      owner_email: string;
      status: string;
      kind: string;
      manifest: string;
      manifest_signature: string | null;
    }>();
  if (!row) return c.json({ error: "not_found" }, 404);
  if (row.status !== "active") return c.json({ error: "yanked" }, 410);

  // #2634: a native version answers its signed claim, manifest and size here; the archive streams from /archive (R2),
  // never through KV or base64. Every native row was published after #1138, so its publisher is set.
  if (row.kind === "native") {
    c.executionCtx.waitUntil(
      c.env.DB.prepare(`UPDATE packages SET downloads = downloads + 1 WHERE id = ?1`)
        .bind(id)
        .run(),
    );
    return c.json({
      id,
      version,
      kind: "native",
      sha256: row.sha256,
      signature: row.signature,
      publisher_email: row.publisher,
      published_at: row.published_at,
      size: row.size,
      manifest: JSON.parse(row.manifest),
      // #2656: the stored text verbatim, the exact bytes the market build key signed (the client verifies these).
      manifest_text: row.manifest,
      manifest_signature: row.manifest_signature,
      archive: `/market/archive/${id}/${version}`,
    });
  }

  const bytes = await c.env.KV.get(row.artifact_key, "arrayBuffer");
  if (!bytes) return c.json({ error: "artifact_missing" }, 404);

  // A row from before #1138 (publisher NULL) was signed over the e-mail. Re-sign it
  // over the masked value, but only when its stored signature still verifies over
  // the e-mail claim, so a D1 edit cannot get a fresh signature. Not written back:
  // no extra query on the download path.
  let publisher = row.publisher;
  let signature = row.signature;
  if (publisher === null) {
    const jwk = c.env.SUPPORTER_SIGNING_JWK;
    // The route always binds both params; ! only narrows Hono's string | undefined.
    const claim = { id: id!, version: version!, sha256: row.sha256, published_at: row.published_at };
    if (!(await verifyClaim(jwk, claimMessage({ ...claim, publisher_email: row.owner_email }), signature))) {
      return c.json({ error: "republish_required" }, 410);
    }
    publisher = await publisherValue(jwk, row.owner_email);
    signature = await signDetached(jwk, claimMessage({ ...claim, publisher_email: publisher }));
  }

  // Best-effort download counter (don't block the response on it).
  c.executionCtx.waitUntil(
    c.env.DB.prepare(`UPDATE packages SET downloads = downloads + 1 WHERE id = ?1`)
      .bind(id)
      .run(),
  );

  return c.json({
    id,
    version,
    sha256: row.sha256,
    signature,
    publisher_email: publisher, // field name kept: every installed app reads it
    published_at: row.published_at,
    blob: bytesToB64(new Uint8Array(bytes)),
  });
}

// DELETE /market/packages/:id — owner-only yank. Keeps rows; flips status so the
// app stops offering/updating it. The signature lets a malicious artifact be
// centrally stopped from spreading.
async function yank(c: Ctx) {
  const email = c.get("email");
  const id = c.req.param("id");
  const pkg = await c.env.DB.prepare(`SELECT owner_email FROM packages WHERE id = ?1`)
    .bind(id)
    .first<{ owner_email: string }>();
  if (!pkg) return c.json({ error: "not_found" }, 404);
  if (pkg.owner_email !== email) return c.json({ error: "not_owner" }, 403);
  await c.env.DB.prepare(`UPDATE packages SET status = 'yanked', updated_at = ?2 WHERE id = ?1`)
    .bind(id, nowSec())
    .run();
  return c.json({ ok: true });
}

// --- helpers ---

/** #1140: an extension or theme publish inflates at most MARKET_MAX_BYTES * 8 (2 MiB at the default 256 KB);
 *  the largest bundled extension unpacks to ~115 KB. A kit uses KIT_UNPACKED_MAX instead. */
const UNPACK_FACTOR = 8;
/** #2541: a kit publish inflates at most 2 MiB. The app installs a Marketplace kit up to 4 MiB
 *  (KitStore.marketByteCap, #2534), so this must never exceed 4_194_304. It is lower for CPU on the Free
 *  plan's 10 ms: in node, inflate + walk + hash measured ~6.5 ms for the agent kit (~810 KB, 86 files) and
 *  ~27 ms at 4 MiB / 1000 members; 2 MiB is the same worst-case inflate an extension already gets (256 KB * 8). */
const KIT_UNPACKED_MAX = 2_097_152;
/** R1140-1: the walk refuses past this many members, so its CPU stays far under the Free plan's
 *  10 ms (QA: 3,900 empty members walked in 5-10 ms in node). The largest bundled extension
 *  (ccpool) packs 4 files. pax ('x', 'g') and GNU long-name ('L', 'K') headers are not members. */
const MAX_MEMBERS = 1000;

/** The app's isHiddenMember rule (RemoteInstaller.swift, #1131): a path component that
 *  starts with "." other than the root "." itself (so "..", "._x" and ".a/b" count). */
const isHiddenPath = (p: string) => p.split("/").some((part) => part !== "." && part.startsWith("."));

/** A member name as the publisher may see it: no control characters, at most 100 code points
 *  (a longer one keeps its head and its tail, where the file name is; cut by code point so no
 *  surrogate pair is split and the JSON stays well formed for the app's decoder). */
function showName(n: string): string {
  const cp = [...n];
  return (cp.length > 100 ? `${cp.slice(0, 40).join("")}…${cp.slice(-59).join("")}` : n).replace(/[\u0000-\u001f\u007f]/g, "?");
}

/** Inflate a gzip body. Stops reading and refuses once the output would pass `cap`,
 *  so at most `cap` bytes are ever kept; a corrupt or truncated stream is "bad". */
async function gunzipCapped(bytes: Uint8Array, cap: number): Promise<Uint8Array | "too_large" | "bad"> {
  const reader = new Response(bytes).body!.pipeThrough(new DecompressionStream("gzip")).getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    for (let r = await reader.read(); !r.done; r = await reader.read()) {
      if (r.value.length > cap - total) {
        reader.cancel().catch(() => {});
        return "too_large";
      }
      chunks.push(r.value);
      total += r.value.length;
    }
  } catch {
    return "bad";
  }
  const out = new Uint8Array(total);
  let at = 0;
  for (const ch of chunks) {
    out.set(ch, at);
    at += ch.length;
  }
  return out;
}

/** bsdtar pads its gzip output with zero bytes to a block, which DecompressionStream refuses as trailing junk.
 *  Returns the tar and the gzip stream alone. The stream ends in [t, t+8] where t is the length without
 *  trailing zeros (the CRC32 / ISIZE trailer can end in zeros itself): at most 9 inflates, only for input
 *  ending in 0x00. Any other trailing byte is still "bad". */
async function gunzipPadded(
  bytes: Uint8Array,
  cap: number,
  inflate: typeof gunzipCapped = gunzipCapped,
): Promise<{ tar: Uint8Array; gz: Uint8Array } | "too_large" | "bad"> {
  let t = bytes.length;
  while (t > 0 && bytes[t - 1] === 0) t--;
  const ends = [];
  for (let n = t; n < bytes.length && n <= t + 8; n++) ends.push(n);
  for (const n of [...ends, bytes.length]) {
    const gz = bytes.subarray(0, n);
    const tar = await inflate(gz, cap);
    if (tar === "too_large") return tar;
    // The trailer's ISIZE must match the inflated length: a cut inside the trailer is not the stream's end,
    // whatever the runtime's inflater says (ISIZE ends in 0x00 for any tar under 16 MiB, so t is often too short).
    if (tar !== "bad" && n >= 18 && ((gz[n - 4] | (gz[n - 3] << 8) | (gz[n - 2] << 16) | (gz[n - 1] << 24)) >>> 0) === tar.length % 2 ** 32)
      return { tar, gz };
  }
  return "bad";
}

/** Read a request body as text, stopping once more than `cap` bytes have arrived (same loop as
 *  gunzipCapped): at most `cap` bytes plus one chunk are held. A missing body reads as "". */
async function readCapped(stream: ReadableStream<Uint8Array> | null, cap: number): Promise<string | "too_large"> {
  if (!stream) return "";
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    const reader = stream.getReader(); // inside the try: a locked stream reads as empty, not a 500
    for (let r = await reader.read(); !r.done; r = await reader.read()) {
      total += r.value.length;
      if (total > cap) {
        reader.cancel().catch(() => {});
        return "too_large";
      }
      chunks.push(r.value);
    }
  } catch {
    return ""; // a broken stream reads as an empty body: invalid_body
  }
  const out = new Uint8Array(total);
  let at = 0;
  for (const ch of chunks) {
    out.set(ch, at);
    at += ch.length;
  }
  return new TextDecoder().decode(out);
}

const utf8 = new TextDecoder();
/** A NUL-terminated header field (or the whole field when it has no NUL). */
function field(b: Uint8Array, at: number, len: number): string {
  const f = b.subarray(at, at + len);
  const z = f.indexOf(0);
  return utf8.decode(z < 0 ? f : f.subarray(0, z));
}

/** An octal header number, or null when the field holds anything but spaces, octal
 *  digits and a NUL/space end (a GNU base-256 number included). At most 12 digits:
 *  below 8^12, exact in a double. */
function octal(h: Uint8Array, at: number, len: number): number | null {
  let i = at;
  while (i < at + len && h[i] === 0x20) i++;
  let n = 0;
  for (; i < at + len && h[i] !== 0 && h[i] !== 0x20; i++) {
    if (h[i] < 0x30 || h[i] > 0x37) return null;
    n = n * 8 + (h[i] - 0x30);
  }
  return n;
}

/** The records of a pax extended header ("<len> <key>=<value>\n"); null when malformed. */
function paxRecords(b: Uint8Array): Map<string, string> | null {
  const out = new Map<string, string>();
  for (let i = 0; i < b.length; ) {
    let j = i;
    let len = 0;
    while (j < b.length && j - i < 10 && b[j] >= 0x30 && b[j] <= 0x39) len = len * 10 + (b[j++] - 0x30);
    // len is checked against the bytes left before it is used as an offset.
    if (j === i || b[j] !== 0x20 || len > b.length - i || len < j - i + 3 || b[i + len - 1] !== 0x0a) return null;
    const rec = b.subarray(j + 1, i + len - 1);
    const eq = rec.indexOf(0x3d);
    if (eq < 0) return null;
    out.set(utf8.decode(rec.subarray(0, eq)), utf8.decode(rec.subarray(eq + 1)));
    i += len;
  }
  return out;
}

/** Walks the tar headers of an inflated archive: every member's name (a pax "path=" from
 *  an 'x' record or a GNU 'L' long name replaces the next header's own; a ustar prefix is
 *  joined; a global 'g' path counts as a name) and whether any header or pax record holds
 *  a user or group name. A type it does not know is a member: its name is read, its data
 *  skipped by its size. null when the bytes are not a whole tar (bad checksum, a size past
 *  the bytes, no end-of-archive block). Stops at the first zero block, as bsdtar does.
 *  "too_many" as soon as the member count passes MAX_MEMBERS: the rest is never walked. */
function tarMembers(data: Uint8Array): { names: string[]; owner: boolean } | "too_many" | null {
  const names: string[] = [];
  let owner = false;
  let count = 0;
  let next: string | null = null;
  for (let off = 0; ; ) {
    if (data.length - off < 512) return null;
    const h = data.subarray(off, off + 512);
    if (h.every((b) => b === 0)) return { names, owner };
    let sum = 0;
    for (let i = 0; i < 512; i++) sum += i >= 148 && i < 156 ? 0x20 : h[i];
    const size = octal(h, 124, 12);
    if (size === null || octal(h, 148, 8) !== sum) return null;
    off += 512;
    const room = data.length - off;
    if (size > room) return null;
    const padded = Math.ceil(size / 512) * 512;
    if (padded > room) return null;
    const body = data.subarray(off, off + size);
    off += padded;
    if (field(h, 265, 32) || field(h, 297, 32)) owner = true;
    const type = h[156];
    if (type === 0x78 || type === 0x67) { // 'x' per-file, 'g' global pax
      const rec = paxRecords(body);
      if (!rec) return null;
      if (rec.get("uname") || rec.get("gname")) owner = true;
      const path = rec.get("path");
      if (path !== undefined && type === 0x78) next = path;
      else if (path !== undefined) names.push(path);
    } else if (type === 0x4c) { // 'L' GNU long name
      next = field(body, 0, body.length);
    } else if (type !== 0x4b) { // 'K' is a GNU long link target, not a name
      if (++count > MAX_MEMBERS) return "too_many";
      const name = field(h, 0, 100);
      const prefix = field(h, 257, 6) === "ustar" ? field(h, 345, 155) : ""; // POSIX "ustar\0" only
      names.push(next ?? (prefix ? `${prefix}/${name}` : name));
      next = null;
    }
  }
}

async function sha256HexBytes(bytes: Uint8Array): Promise<string> {
  return hexBytes(await crypto.subtle.digest("SHA-256", bytes));
}

function hexBytes(digest: ArrayBuffer): string {
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

function bytesToB64(bytes: Uint8Array): string {
  let s = "";
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s);
}

// Public: browse + download. Authenticated: publish + yank.
market.get("/index", index);
market.get("/packages", listPackages);
market.get("/packages/:id", packageDetail);
market.get("/download/:id/:version", download);
market.get("/archive/:id/:version", archive);
market.post("/publish", requireSession, publish);
market.post("/publish/native", publishNative); // #2656: the build pipeline's bearer token, not a session
market.delete("/packages/:id", requireSession, yank);

export { market, claimMessage, publisherValue, gunzipPadded, storeArchive };
