// #1138: no public Marketplace route returns the publisher e-mail; the signed claim carries
// the masked publisher value. Drives the real market.ts (node 24 strips its types) over
// node:sqlite with every migration applied, an in-memory KV, and an Ed25519 key pair made
// here. Nothing leaves the process.
import { registerHooks } from "node:module";
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { createHash } from "node:crypto";
import { gzipSync, inflateRawSync } from "node:zlib";

// The Worker's sources import siblings without an extension (the bundler resolves them).
registerHooks({
  resolve(spec, ctx, next) {
    if (spec.startsWith("./") && !/\.\w+$/.test(spec)) return next(`${spec}.ts`, ctx);
    return next(spec, ctx);
  },
});
const { market, claimMessage, publisherValue, gunzipPadded } = await import("../src/market.ts");

const PUB = "publisher@example.com";
const OTHER = PUB.replace("publisher@", "publisher2@"); // a second account, same reserved domain
const TOKEN = { [PUB]: "t-pub", [OTHER]: "t-other" };
const MIGRATIONS = new URL("../migrations/", import.meta.url);

const genJwk = async () => {
  const kp = await crypto.subtle.generateKey({ name: "Ed25519" }, true, ["sign", "verify"]);
  return { priv: JSON.stringify(await crypto.subtle.exportKey("jwk", kp.privateKey)), pub: kp.publicKey };
};
// One key per process: jwt.ts caches the imported signing key.
const KEY = await genJwk();

// The app's check (RemoteInstaller.fetchFromMarket): rebuild the claim from the answer, verify.
const verifies = (dl, publisher = dl.publisher_email) =>
  crypto.subtle.verify(
    "Ed25519",
    KEY.pub,
    Buffer.from(dl.signature, "base64url"),
    new TextEncoder().encode(
      claimMessage({ id: dl.id, version: dl.version, sha256: dl.sha256, publisher_email: publisher, published_at: dl.published_at }),
    ),
  );

// A D1 stand-in over node:sqlite (as pushStore.test.mjs), counting the statements it ran.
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

// #1140: a small tar writer (ustar headers with the checksum filled in), so publish gets a real
// archive. Entry: { name, data?, type? ("0" file, "5" dir, "x"/"g" pax, "L" GNU long name), prefix? (raw bytes
// at offset 345), uname?, gname?, magic? ("gnu": "ustar  \0", whose offset 345 is not a prefix) }.
function tar(entries) {
  const out = [];
  for (const e of entries) {
    const data = Buffer.from(e.data ?? "");
    const h = Buffer.alloc(512);
    h.write(e.name, 0, 100, "latin1");
    h.write("0000644\0", 100);
    h.write("0000000\0", 108);
    h.write("0000000\0", 116);
    h.write(`${data.length.toString(8).padStart(11, "0")}\0`, 124);
    h.write("00000000000\0", 136);
    h.write(e.type ?? "0", 156);
    h.write(e.magic === "gnu" ? "ustar  \0" : "ustar\u000000", 257);
    if (e.uname) h.write(e.uname, 265);
    if (e.gname) h.write(e.gname, 297);
    if (e.prefix) h.write(e.prefix, 345);
    h.write("        ", 148);
    let sum = 0;
    for (const b of h) sum += b;
    h.write(`${sum.toString(8).padStart(6, "0")}\0 `, 148);
    out.push(h, data, Buffer.alloc((512 - (data.length % 512)) % 512));
  }
  out.push(Buffer.alloc(1024));
  return Buffer.concat(out);
}
// pax records "<len> <key>=<value>\n", the length counting its own digits.
const pax = (records) =>
  Object.entries(records)
    .map(([k, v]) => {
      const rest = ` ${k}=${v}\n`;
      let n = Buffer.byteLength(rest) + 1;
      while (String(n).length + Buffer.byteLength(rest) !== n) n++;
      return `${n}${rest}`;
    })
    .join("");
// What the app packs from an extension folder (root "./", members under it).
const cleanTar = (id, version) =>
  tar([
    { name: "./", type: "5" },
    { name: "./extension.toml", data: `id = "${id}"\nversion = "${version}"\n` },
    { name: "./init.lua", data: "return {}\n" },
  ]);

function setup() {
  const raw = new DatabaseSync(":memory:");
  for (const f of readdirSync(MIGRATIONS).filter((n) => n.endsWith(".sql")).sort()) {
    raw.exec(readFileSync(new URL(f, MIGRATIONS), "utf8"));
  }
  for (const [email, token] of Object.entries(TOKEN)) {
    raw.prepare(`INSERT INTO sessions VALUES (?, ?, 0, 0, NULL)`).run(createHash("sha256").update(token).digest("hex"), email);
  }
  const kv = new Map();
  const log = [];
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
    SUPPORTER_SIGNING_JWK: KEY.priv,
  };
  const pending = [];
  const ctx = { waitUntil: (p) => pending.push(p), passThroughOnException() {}, props: {} };
  const req = async (path, init = {}) => {
    const r = await market.request(path, init, env, ctx);
    await Promise.all(pending.splice(0));
    const text = await r.text();
    return { status: r.status, text, json: JSON.parse(text) };
  };
  const publish = (email, id, version = "1.0.0", blob = gzipSync(cleanTar(id, version)), extra = {}) =>
    req("/publish", {
      method: "POST",
      headers: { Authorization: `Bearer ${TOKEN[email]}`, "Content-Type": "application/json" },
      body: JSON.stringify({
        manifest: { id, version, name: id, title: `T ${id}`, author: "Example Author", description: "d" },
        blob: Buffer.from(blob).toString("base64"),
        ...extra,
      }),
    });
  return { raw, env, kv, log, req, publish };
}

test("publish then download: the masked value, a signature that verifies over the claim with it", async () => {
  const t = setup();
  assert.equal((await t.publish(PUB, "com.example.one")).status, 200);
  const dl = await t.req("/download/com.example.one/1.0.0");
  assert.equal(dl.status, 200);
  const v = await publisherValue(KEY.priv, PUB);
  assert.match(v, /^pub_[0-9a-f]{16}$/);
  assert.equal(dl.json.publisher_email, v);
  assert.equal(await verifies(dl.json), true, "the app's check passes");
  assert.equal(await verifies(dl.json, PUB), false, "the claim is not signed over the e-mail");
  const row = t.raw.prepare(`SELECT publisher FROM package_versions WHERE package_id = ?`).get("com.example.one");
  assert.equal(row.publisher, v, "the signed value is stored");
  const owner = t.raw.prepare(`SELECT owner_email FROM packages WHERE id = ?`).get("com.example.one");
  assert.equal(owner.owner_email, PUB, "the real e-mail stays stored for ownership");
});

test("no public route body contains the publisher e-mail", async () => {
  const t = setup();
  await t.publish(PUB, "com.example.one");
  await t.publish(PUB, "com.example.one", "1.1.0");
  await t.publish(PUB, "com.example.two");
  await t.publish(PUB, "com.example.kit", "1.0.0", undefined, { kind: "kit", preview: { pieces: [] } });
  const paths = [
    "/index",
    "/packages",
    "/packages?sort=downloads",
    "/packages?q=example",
    "/packages?q=publisher",
    "/packages?kind=extension",
    "/packages?kind=kit",
    "/packages?kits=1",
    "/packages/com.example.kit",
    "/packages/com.example.one",
    "/packages/com.example.two",
    "/download/com.example.one/1.0.0",
    "/download/com.example.one/1.1.0",
    "/download/com.example.two/1.0.0",
    "/download/com.example.one/9.9.9",
    "/packages/com.example.none",
  ];
  for (const p of paths) {
    const r = await t.req(p);
    assert.ok(r.status === 200 || r.status === 404, `${p}: ${r.status}`);
    assert.ok(!r.text.toLowerCase().includes(PUB), `${p} returned the e-mail`);
  }
  // A yanked package's download answers 410 without it too.
  await t.req("/packages/com.example.two", { method: "DELETE", headers: { Authorization: `Bearer ${TOKEN[PUB]}` } });
  const y = await t.req("/download/com.example.two/1.0.0");
  assert.equal(y.status, 410);
  assert.ok(!y.text.includes(PUB));
});

test("two packages of one publisher carry the same value, two publishers different ones", async () => {
  const t = setup();
  await t.publish(PUB, "com.example.one");
  await t.publish(PUB, "com.example.two");
  await t.publish(OTHER, "com.example.three");
  const a = (await t.req("/download/com.example.one/1.0.0")).json.publisher_email;
  const b = (await t.req("/download/com.example.two/1.0.0")).json.publisher_email;
  const c = (await t.req("/download/com.example.three/1.0.0")).json.publisher_email;
  assert.equal(a, b);
  assert.notEqual(a, c);
  assert.equal(await publisherValue(KEY.priv, PUB.toUpperCase()), a, "the address's case does not matter");
});

test("the value is keyed: not a plain hash of the address, and another server key gives another", async () => {
  const v = await publisherValue(KEY.priv, PUB);
  for (const plain of [createHash("sha256").update(PUB).digest("hex"), createHash("sha1").update(PUB).digest("hex")]) {
    assert.ok(!v.includes(plain.slice(0, 16)), "a guessed address hashed without the key reproduces it");
  }
  const other = await genJwk();
  assert.notEqual(await publisherValue(other.priv, PUB), v);
  await assert.rejects(publisherValue(JSON.stringify({ kty: "OKP", crv: "Ed25519", x: "AA" }), PUB));
});

test("ownership still refuses another account (publish and yank)", async () => {
  const t = setup();
  await t.publish(PUB, "com.example.one");
  const p = await t.publish(OTHER, "com.example.one", "2.0.0");
  assert.equal(p.status, 403);
  assert.equal(p.json.error, "not_owner");
  const y = await t.req("/packages/com.example.one", { method: "DELETE", headers: { Authorization: `Bearer ${TOKEN[OTHER]}` } });
  assert.equal(y.status, 403);
  assert.ok(!p.text.includes(PUB) && !y.text.includes(PUB));
  assert.equal((await t.publish(PUB, "com.example.one", "2.0.0")).status, 200, "the owner still publishes");
});

// A row the Worker before #1138 wrote: its INSERT (base market.ts) has no publisher column, so on
// the new schema the column is NULL and the signature covers the e-mail.
async function legacyRow(t, id, sha = createHash("sha256").update("legacy").digest("hex")) {
  const now = 1_800_000_000;
  const sig = Buffer.from(
    await crypto.subtle.sign(
      { name: "Ed25519" },
      await crypto.subtle.importKey("jwk", JSON.parse(KEY.priv), { name: "Ed25519" }, false, ["sign"]),
      new TextEncoder().encode(claimMessage({ id, version: "1.0.0", sha256: sha, publisher_email: PUB, published_at: now })),
    ),
  ).toString("base64url");
  t.raw
    .prepare(`INSERT INTO package_versions
         (package_id, version, manifest, sha256, signature, size, artifact_key, published_at)
       VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)`)
    .run(id, "1.0.0", "{}", sha, sig, 6, `pkg:${id}:1.0.0`, now);
  t.raw
    .prepare(`INSERT INTO packages (id, owner_email, name, title, description, author, latest_version, created_at, updated_at, kind)
       VALUES (?, ?, ?, ?, '', 'a', '1.0.0', ?, ?, 'theme')`)
    .run(id, PUB, id, id, now, now);
  await t.env.KV.put(`pkg:${id}:1.0.0`, new TextEncoder().encode("legacy"));
}

test("a legacy row (signed over the e-mail) is re-signed over the masked value on download", async () => {
  const t = setup();
  await legacyRow(t, "com.example.legacy");
  const dl = await t.req("/download/com.example.legacy/1.0.0");
  assert.equal(dl.status, 200);
  assert.equal(dl.json.publisher_email, await publisherValue(KEY.priv, PUB));
  assert.ok(!dl.text.includes(PUB));
  assert.equal(await verifies(dl.json), true);
  const row = t.raw.prepare(`SELECT publisher FROM package_versions WHERE package_id = ?`).get("com.example.legacy");
  assert.equal(row.publisher, null, "not written back");
});

test("a legacy row whose stored signature does not verify is refused, not re-signed", async () => {
  const t = setup();
  await legacyRow(t, "com.example.legacy");
  t.raw.prepare(`UPDATE package_versions SET sha256 = ? WHERE package_id = ?`).run("ab".repeat(32), "com.example.legacy");
  const dl = await t.req("/download/com.example.legacy/1.0.0");
  assert.equal(dl.status, 410);
  assert.equal(dl.json.error, "republish_required");
  assert.ok(!dl.text.includes(PUB));
});

test("download spends the D1 queries it did before: the row SELECT and the counter UPDATE", async () => {
  const t = setup();
  await t.publish(PUB, "com.example.one");
  await legacyRow(t, "com.example.legacy");
  for (const p of ["/download/com.example.one/1.0.0", "/download/com.example.legacy/1.0.0"]) {
    t.log.length = 0;
    assert.equal((await t.req(p)).status, 200);
    assert.equal(t.log.length, 2, `${p}: ${t.log.join(" | ")}`);
  }
});

// #1140: publish refuses an archive whose members are hidden, before any D1 or KV access.
const LONG = `./lib/${"a".repeat(120)}`;
// requireSession's two statements (SELECT, UPDATE sessions) run before publish; nothing after them.
const marketSql = (t) => t.log.filter((s) => !/\bsessions\b/.test(s));
const refused = async (t, blob) => {
  const r = await t.publish(PUB, "com.example.one", "1.0.0", gzipSync(blob));
  assert.deepEqual(marketSql(t), [], "no D1 statement");
  assert.equal(t.kv.size, 0, "no KV write (rate limit or artifact)");
  assert.ok(Object.values(r.json).every((v) => typeof v === "string"), "the app decodes the body as [String: String]");
  return r;
};

test("a clean archive publishes: root ./, a pax record without a path, a GNU long name, a prefix, a dotted file name", async () => {
  const t = setup();
  const blob = tar([
    { name: "./", type: "5" },
    { name: "./extension.toml", data: "id = 1\n" },
    { name: "./PaxHeader/init.lua", type: "x", data: pax({ mtime: "1.5" }) },
    { name: "./init.lua", data: "return {}\n" },
    { name: "././@LongLink", type: "L", data: `${LONG}/util.lua\0` },
    { name: LONG.slice(0, 100), data: "x" },
    { name: "util.v2.lua", prefix: "lib/sub", data: "x" },
  ]);
  const r = await t.publish(PUB, "com.example.one", "1.0.0", gzipSync(blob));
  assert.equal(r.status, 200, r.text);
  assert.ok(t.kv.has("pkg:com.example.one:1.0.0"));
});

test("hidden members are refused with the name in the error, and nothing is written", async () => {
  const rows = [
    ["top level", [{ name: "./.DS_Store", data: "x" }], "./.DS_Store"],
    ["at depth", [{ name: "./lib/" }, { name: "./lib/.state/notes.txt", data: "x" }], "./lib/.state/notes.txt"],
    ["AppleDouble", [{ name: "./._init.lua", data: "x" }], "./._init.lua"],
    ["hidden folder entry", [{ name: "./.state/", type: "5" }], "./.state/"],
    ["dot-dot", [{ name: "./lib/../x.lua", data: "x" }], "./lib/../x.lua"],
    [
      "pax long name",
      [{ name: "./PaxHeader/n", type: "x", data: pax({ path: `${LONG}/.state/notes.txt` }) }, { name: LONG.slice(0, 100), data: "x" }],
      "aaaa/.state/notes.txt", // a name past 100 chars is shown by its head and tail
    ],
    ["pax global path", [{ name: "GlobalHead", type: "g", data: pax({ path: "./.state" }) }], "./.state"],
    ["GNU long name", [{ name: "././@LongLink", type: "L", data: `${LONG}/._util.lua\0` }, { name: LONG.slice(0, 100), data: "x" }], "aaaa/._util.lua"],
    ["ustar prefix", [{ name: "notes.txt", prefix: "lib/.state", data: "x" }], "lib/.state/notes.txt"],
    ["bare name, no slash", [{ name: ".DS_Store", data: "x" }], ".DS_Store"],
    ["bare AppleDouble, no slash", [{ name: "._init.lua", data: "x" }], "._init.lua"],
    ["at depth, no leading ./", [{ name: "lib/.state/notes.txt", data: "x" }], "lib/.state/notes.txt"],
  ];
  // The ustar name under a pax path or a GNU long name (LONG cut at 100) is not hidden itself.
  for (const [what, members, name] of rows) {
    const t = setup();
    const r = await refused(t, tar([{ name: "./", type: "5" }, { name: "./init.lua", data: "x" }, ...members]));
    assert.equal(r.status, 400, `${what}: ${r.text}`);
    assert.ok(r.json.error.includes(name), `${what}: ${r.json.error}`);
    assert.ok(!r.json.error.includes("./init.lua"), `${what}: a clean member was named`);
  }
});

test("more than ten hidden members: ten names, the rest counted; control characters are not echoed", async () => {
  const t = setup();
  const many = Array.from({ length: 12 }, (_, i) => ({ name: `./.h${String(i).padStart(2, "0")}\n`, data: "x" }));
  const r = await refused(t, tar(many));
  assert.equal(r.status, 400);
  assert.ok(r.json.error.includes("./.h09?") && !r.json.error.includes("./.h10"), r.json.error);
  assert.ok(r.json.error.includes("(+2 more)"), r.json.error);
  assert.ok(!/[\u0000-\u001f]/.test(r.json.error));
});

test("a user or group name in a header or a pax record is refused (each of the four places alone)", async () => {
  for (const members of [
    [{ name: "./init.lua", uname: "example", data: "x" }],
    [{ name: "./init.lua", gname: "staff", data: "x" }],
    [{ name: "./PaxHeader/init.lua", type: "x", data: pax({ uname: "example" }) }, { name: "./init.lua", data: "x" }],
    [{ name: "./PaxHeader/init.lua", type: "x", data: pax({ gname: "staff" }) }, { name: "./init.lua", data: "x" }],
  ]) {
    const t = setup();
    const r = await refused(t, tar(members));
    assert.equal(r.status, 400, r.text);
    assert.match(r.json.error, /user or group name/);
    assert.ok(!r.json.error.includes("example") && !r.json.error.includes("staff"), "the name is not echoed");
  }
});

test("a gzip stream past the unpacked cap is refused without inflating it all", async () => {
  const t = setup();
  const BIG = 64 << 20; // 64 MiB of one member, ~64 KB gzipped: under the 256 KB packed limit
  const gz = gzipSync(tar([{ name: "./big.lua", data: Buffer.alloc(BIG) }]), { level: 9 });
  assert.ok(gz.length < 262_144);
  const Real = globalThis.DecompressionStream;
  let seen = 0;
  globalThis.DecompressionStream = class {
    constructor(format) {
      const ds = new Real(format);
      this.writable = ds.writable;
      this.readable = ds.readable.pipeThrough(new TransformStream({ transform: (ch, ctl) => (seen += ch.length, ctl.enqueue(ch)) }));
    }
  };
  try {
    const r = await t.publish(PUB, "com.example.one", "1.0.0", gz);
    assert.equal(r.status, 413, r.text);
    assert.equal(r.json.error, "The extension is too large to publish once unpacked (2048 KB max).");
  } finally {
    globalThis.DecompressionStream = Real;
  }
  assert.ok(seen > 0 && seen < (2 << 20) + (1 << 20), `inflated ${seen} bytes`);
  assert.deepEqual(marketSql(t), []);
  assert.equal(t.kv.size, 0);
});

test("a truncated, corrupt or non-tar gzip body is refused as not_gzip, never a 500", async () => {
  const good = cleanTar("com.example.one", "1.0.0");
  const badSum = Buffer.from(good);
  badSum[0] ^= 1;
  const pastEnd = tar([{ name: "./init.lua", data: "x".repeat(600) }]).subarray(0, 512 + 600);
  // A member of 512 bytes whose size is written base-256 (GNU) and whose data is itself a header
  // block: a reader taking the field as 0 would walk that block as the next member.
  const base256 = tar([{ name: "./a.bin", data: tar([{ name: "./x.lua" }]).subarray(0, 512) }]);
  const h2 = base256.subarray(0, 512);
  h2.fill(0, 124, 136);
  h2[124] = 0x80;
  h2[134] = 0x02; // 0x0200 = 512
  h2.write("        ", 148);
  h2.write(`${h2.reduce((a, x) => a + x, 0).toString(8).padStart(6, "0")}\0 `, 148);
  const badPax = tar([{ name: "./PaxHeader/x", type: "x", data: "99 path=./x\n" }, { name: "./x", data: "x" }]);
  const gz = gzipSync(good);
  for (const [what, blob] of [
    ["non-tar text", gzipSync(Buffer.from("com.example.one@1.0.0"))],
    ["non-tar block", gzipSync(Buffer.alloc(2048, 0x41))],
    ["no end-of-archive block", gzipSync(good.subarray(0, good.length - 1024))],
    ["bad checksum", gzipSync(badSum)],
    ["size past the bytes", gzipSync(pastEnd)],
    ["base-256 size", gzipSync(base256)],
    ["pax record length past its data", gzipSync(badPax)],
    ["truncated gzip stream", gz.subarray(0, gz.length - 12)],
    ["corrupt deflate data", Buffer.concat([gz.subarray(0, 10), Buffer.alloc(40, 0xff)])],
  ]) {
    const t = setup();
    const r = await t.publish(PUB, "com.example.one", "1.0.0", blob);
    assert.equal(r.status, 400, `${what}: ${r.text}`);
    assert.equal(r.json.error, "not_gzip", what);
    assert.deepEqual(marketSql(t), [], what);
    assert.equal(t.kv.size, 0, what);
  }
});

test("publish spends the D1 statements it did before: the session pair, owner SELECT, dupe SELECT, one batch", async () => {
  const t = setup();
  assert.equal((await t.publish(PUB, "com.example.one")).status, 200);
  assert.deepEqual(t.log.map((s) => s.trim().split(/\s+/).slice(0, 2).join(" ")), [
    "SELECT email,",
    "UPDATE sessions",
    "SELECT owner_email,",
    "SELECT 1",
    "BATCH",
  ]);
});

test("a long name names one member only: a hidden member after a long-named clean one is refused", async () => {
  const longPax = { name: "./PaxHeader/n", type: "x", data: pax({ path: `${LONG}/clean.lua` }) };
  const longGnu = { name: "././@LongLink", type: "L", data: `${LONG}/clean.lua\0` };
  for (const [lead, hidden] of [[longPax, "./.DS_Store"], [longGnu, "./._init.lua"]]) {
    const t = setup();
    const r = await refused(t, tar([lead, { name: LONG.slice(0, 100), data: "x" }, { name: hidden, data: "x" }]));
    assert.equal(r.status, 400, `${lead.type}: ${r.text}`);
    assert.equal(r.json.error, `Hidden files can't be published: ${hidden}. Update Prosper and publish again.`);
  }
  const t = setup();
  const ok = tar([longPax, { name: LONG.slice(0, 100), data: "x" }, { name: "./a.lua", data: "x" }, { name: "./b.lua", data: "x" }]);
  assert.equal((await t.publish(PUB, "com.example.one", "1.0.0", gzipSync(ok))).status, 200);
});

test("under the GNU magic the bytes at offset 345 are not a prefix", async () => {
  const t = setup();
  const clean = tar([{ name: "./init.lua", magic: "gnu", prefix: ".x", data: "x" }]);
  assert.equal((await t.publish(PUB, "com.example.one", "1.0.0", gzipSync(clean))).status, 200, "a dot at 345 under GNU magic");
  const t2 = setup();
  const r = await refused(t2, tar([{ name: "./.DS_Store", magic: "gnu", prefix: "lib", data: "x" }]));
  assert.equal(r.status, 400);
  assert.equal(r.json.error, "Hidden files can't be published: ./.DS_Store. Update Prosper and publish again.");
});

// R1140-1: the walk refuses past 1000 members (pax and GNU long-name headers are not members).
const CAP = 1000;
const CAP_ERROR = "The extension has too many files to publish (1000 max).";
const files = (n) => Array.from({ length: n }, (_, i) => ({ name: `./f${String(i).padStart(4, "0")}.lua` }));
const capGz = (blob) => {
  const gz = gzipSync(blob);
  assert.ok(gz.length < 262_144, `fixture gzips to ${gz.length} bytes`);
  return gz;
};

test("an archive of exactly the member cap publishes; one member more is refused with a string-only 400", async () => {
  const t = setup();
  const r = await t.publish(PUB, "com.example.one", "1.0.0", capGz(tar(files(CAP))));
  assert.equal(r.status, 200, r.text);
  const t2 = setup();
  const r2 = await refused(t2, tar(files(CAP + 1)));
  assert.equal(r2.status, 400, r2.text);
  assert.deepEqual(r2.json, { error: CAP_ERROR });
});

test("pax and GNU long-name headers do not count as members", async () => {
  // CAP members, each after a pax 'x' record, and one GNU 'L' header: 2001 headers, CAP members.
  const t = setup();
  const entries = files(CAP).flatMap((f) => [{ name: "./PaxHeader/f", type: "x", data: pax({ mtime: "1.5" }) }, f]);
  entries.splice(-1, 0, { name: "././@LongLink", type: "L", data: `${LONG}/x.lua\0` }); // names the last member
  const r = await t.publish(PUB, "com.example.one", "1.0.0", capGz(tar(entries)));
  assert.equal(r.status, 200, r.text);
});

test("the walk stops as the member cap is passed: a hidden member and a broken header after it are never read", async () => {
  const t = setup();
  const walked = tar([...files(CAP + 1), { name: "./.DS_Store", data: "x" }]);
  // Drop the end-of-archive block and end in a non-tar block: a full walk would refuse as not_gzip.
  const blob = Buffer.concat([walked.subarray(0, walked.length - 1024), Buffer.alloc(2048, 0x41)]);
  const r = await refused(t, blob);
  assert.equal(r.status, 400, r.text);
  assert.deepEqual(r.json, { error: CAP_ERROR });
});

test("a long hidden name is cut by code point: the error is well formed and keeps the file name", async () => {
  // UTF-16 cuts at 40 and at -59 would both fall inside a surrogate pair here.
  const name = `./li/${"\u{1F600}".repeat(100)}/.state/note.txt`;
  assert.ok(!name.slice(0, 40).isWellFormed() && !name.slice(-59).isWellFormed(), "the fixture splits pairs at UTF-16 cuts");
  const t = setup();
  const r = await refused(t, tar([{ name: "./PaxHeader/n", type: "x", data: pax({ path: name }) }, { name: "./n", data: "x" }]));
  assert.equal(r.status, 400);
  assert.ok(r.json.error.isWellFormed(), "no lone surrogate");
  assert.ok(r.json.error.endsWith("\u{1F600}/.state/note.txt. Update Prosper and publish again."), r.json.error);
});

// The app (MarketClient.swift errorText + errorDescription): decode the body as [String: String]; a known
// "error" code maps to its friendly text, else "Marketplace error (<code>): <error>", and a failed decode
// leaves only "Marketplace error (<code>)."
const APP_FRIENDLY = {
  too_large: "The extension is too large to publish (256 KB max).",
  preview_too_large: "The theme preview is too large to publish.",
};
const appText = (code, body) => {
  const msg = Object.values(body).every((v) => typeof v === "string") ? body.error : undefined;
  return msg === undefined ? `Marketplace error (${code}).` : APP_FRIENDLY[msg] ?? `Marketplace error (${code}): ${msg}`;
};

test("the 413 bodies are string-only, so the app shows its friendly text", async () => {
  const send = (t, blob, preview) =>
    t.req("/publish", {
      method: "POST",
      headers: { Authorization: `Bearer ${TOKEN[PUB]}`, "Content-Type": "application/json" },
      body: JSON.stringify({
        manifest: { id: "com.example.one", version: "1.0.0", name: "n", title: "T", author: "A" },
        blob: Buffer.from(blob).toString("base64"),
        preview,
      }),
    });
  const gzipish = (n) => Buffer.concat([Buffer.from([0x1f, 0x8b]), Buffer.alloc(n - 2)]);
  for (const [what, blob, preview, text] of [
    ["encoded length", gzipish(262_144 + 300), undefined, APP_FRIENDLY.too_large],
    ["decoded size", gzipish(262_145), undefined, APP_FRIENDLY.too_large],
    ["preview", gzipSync(cleanTar("com.example.one", "1.0.0")), { c: "x".repeat(16_400) }, APP_FRIENDLY.preview_too_large],
  ]) {
    const t = setup();
    const r = await send(t, blob, preview);
    assert.equal(r.status, 413, `${what}: ${r.text}`);
    assert.ok(Object.values(r.json).every((v) => typeof v === "string"), `${what}: ${r.text}`);
    assert.equal(appText(r.status, r.json), text, what);
    assert.equal(t.kv.size, 0, what);
  }
});

// #1248: ids under com.prosper. (built-in extensions) and ids over 128 characters are refused before any
// D1 statement or KV write; near misses stay accepted.
const idOf = (n) => `org.example.${"a".repeat(n - "org.example.".length)}`;
test("publish id rules: reserved namespace and the 128 cap, row by row", async () => {
  const rows = [
    // [id, accepted, error code when refused]
    ["com.prosper.files", false, "reserved_id"],
    ["COM.PROSPER.FILES", false, "reserved_id"],
    ["Com.Prosper.Theme.Amber", false, "reserved_id"],
    ["com.prosper.x", false, "reserved_id"],
    ["com.prosper", false, "reserved_id"],
    ["COM.PROSPER", false, "reserved_id"],
    ["Com.Prosper", false, "reserved_id"],
    ["com.prosperity.kit", true],
    ["org.example.com.prosper.kit", true],
    ["com.prosper-kit.example", true],
    ["eu.example.prosper", true],
    [idOf(128), true],
    [idOf(129), false, "invalid_id"],
    [`com.prosper.${"a".repeat(130)}`, false, "invalid_id"],
  ];
  for (const [id, ok, code] of rows) {
    const t = setup();
    const r = await t.publish(PUB, id);
    if (ok) {
      assert.equal(r.status, 200, `${id.slice(0, 40)}: ${r.text}`);
      assert.ok(t.kv.has(`pkg:${id}:1.0.0`), id.slice(0, 40));
    } else {
      assert.equal(r.status, 400, `${id.slice(0, 40)}: ${r.text}`);
      assert.deepEqual(r.json, { error: code }, id.slice(0, 40));
      assert.deepEqual(marketSql(t), [], `${id.slice(0, 40)}: no D1 statement`);
      assert.equal(t.kv.size, 0, `${id.slice(0, 40)}: no KV write`);
    }
  }
});

test("an accepted publish under the new rules spends the same D1 statements and KV puts", async () => {
  const t = setup();
  assert.equal((await t.publish(PUB, "com.prosperity.kit")).status, 200);
  assert.equal(t.log.length, 5, "session pair, owner SELECT, dupe SELECT, one batch");
  assert.deepEqual([...t.kv.keys()].sort(), ["pkg:com.prosperity.kit:1.0.0", `rl:publish:${PUB}`]);
});

// #1248 round 2: a manifest id or version that is not a string is a 400, never a 500; no D1, no KV.
test("publish: a non-string manifest id or version is refused as invalid_id / invalid_version; a title, name or author that is not a non-empty string as missing_fields; a non-string description, icon or license as invalid_fields", async () => {
  const rows = [
    // [field, value, error code]
    ["id", 5, "invalid_id"],
    ["id", {}, "invalid_id"],
    ["id", [], "invalid_id"],
    ["id", true, "invalid_id"],
    ["id", null, "invalid_id"],
    ["version", 5, "invalid_version"],
    ["version", {}, "invalid_version"],
    ["version", [], "invalid_version"],
    ["version", true, "invalid_version"],
    ["version", null, "invalid_version"],
    ["title", 5, "missing_fields"],
    ["title", {}, "missing_fields"],
    ["title", [], "missing_fields"],
    ["title", true, "missing_fields"],
    ["title", null, "missing_fields"],
    ["title", "", "missing_fields"],
    ["name", 5, "missing_fields"],
    ["name", {}, "missing_fields"],
    ["name", [], "missing_fields"],
    ["name", true, "missing_fields"],
    ["name", null, "missing_fields"],
    ["name", "", "missing_fields"],
    ["author", 5, "missing_fields"],
    ["author", {}, "missing_fields"],
    ["author", [], "missing_fields"],
    ["author", true, "missing_fields"],
    ["author", null, "missing_fields"],
    ["author", "", "missing_fields"],
    ["description", 5, "invalid_fields"],
    ["description", {}, "invalid_fields"],
    ["description", [], "invalid_fields"],
    ["description", true, "invalid_fields"],
    ["icon", 5, "invalid_fields"],
    ["icon", {}, "invalid_fields"],
    ["icon", [], "invalid_fields"],
    ["icon", true, "invalid_fields"],
    ["license", 5, "invalid_fields"],
    ["license", {}, "invalid_fields"],
    ["license", [], "invalid_fields"],
    ["license", true, "invalid_fields"],
  ];
  for (const [field, value, code] of rows) {
    const t = setup();
    const manifest = { id: "org.example.kit", version: "1.0.0", name: "n", title: "T", author: "A", [field]: value };
    const r = await t.req("/publish", {
      method: "POST",
      headers: { Authorization: `Bearer ${TOKEN[PUB]}`, "Content-Type": "application/json" },
      body: JSON.stringify({ manifest, blob: Buffer.from(gzipSync(cleanTar("org.example.kit", "1.0.0"))).toString("base64") }),
    });
    const name = `${field}=${JSON.stringify(value)}`;
    assert.equal(r.status, 400, `${name}: ${r.text}`);
    assert.deepEqual(r.json, { error: code }, name);
    assert.deepEqual(marketSql(t), [], `${name}: no D1 statement`);
    assert.equal(t.kv.size, 0, `${name}: no KV write`);
  }
});

test("publish: optional manifest fields absent or plain strings are accepted", async () => {
  for (const extra of [{}, { description: "d", icon: "i.png", license: "MIT" }, { icon: null, license: null }]) {
    const t = setup();
    const r = await t.req("/publish", {
      method: "POST",
      headers: { Authorization: `Bearer ${TOKEN[PUB]}`, "Content-Type": "application/json" },
      body: JSON.stringify({ manifest: { id: "org.example.kit", version: "1.0.0", name: "n", title: "T", author: "A", ...extra }, blob: Buffer.from(gzipSync(cleanTar("org.example.kit", "1.0.0"))).toString("base64") }),
    });
    assert.equal(r.status, 200, `${JSON.stringify(extra)}: ${r.text}`);
  }
});

// #1248 round 4: invalid base64 is a 400, and the manifest is capped at 16384 characters of JSON; no D1, no KV.
const rawPublish = (t, manifest, blob) =>
  t.req("/publish", {
    method: "POST",
    headers: { Authorization: `Bearer ${TOKEN[PUB]}`, "Content-Type": "application/json" },
    body: JSON.stringify({ manifest, blob }),
  });
const goodBlob = Buffer.from(gzipSync(cleanTar("org.example.kit", "1.0.0"))).toString("base64");
const baseManifest = { id: "org.example.kit", version: "1.0.0", name: "n", title: "T", author: "A" };

test("publish: a blob that is not valid base64 is a 400 invalid_body, no D1 statement, no KV write", async () => {
  for (const blob of ["AAAA*AAA", "AAAAA", "A===", "!!!!"]) {
    const t = setup();
    const r = await rawPublish(t, baseManifest, blob);
    assert.equal(r.status, 400, `${blob}: ${r.text}`);
    assert.deepEqual(r.json, { error: "invalid_body" }, blob);
    assert.deepEqual(marketSql(t), [], `${blob}: no D1 statement`);
    assert.equal(t.kv.size, 0, `${blob}: no KV write`);
  }
});

test("publish: a manifest of exactly 16384 characters is accepted, one more is refused with no D1 and no rate-limit key", async () => {
  const fill = (n) => {
    const m = { ...baseManifest, description: "" };
    m.description = "x".repeat(n - JSON.stringify(m).length);
    assert.equal(JSON.stringify(m).length, n);
    return m;
  };
  const ok = setup();
  const a = await rawPublish(ok, fill(16_384), goodBlob);
  assert.equal(a.status, 200, a.text);
  assert.equal(ok.log.length, 5, "session pair, owner SELECT, dupe SELECT, one batch");
  assert.deepEqual([...ok.kv.keys()].sort(), ["pkg:org.example.kit:1.0.0", `rl:publish:${PUB}`]);
  const over = setup();
  const b = await rawPublish(over, fill(16_385), goodBlob);
  assert.equal(b.status, 400, b.text);
  assert.deepEqual(b.json, { error: "manifest_too_large" });
  assert.deepEqual(marketSql(over), [], "no D1 statement");
  assert.equal(over.kv.size, 0, "no KV write, rate-limit key untouched");
});

// #1248 round 5 (R1248-7): the publish body is bounded before it is parsed. The kind is a body field, so the
// bound follows the larger packed cap (#2541): MARKET_KIT_MAX_BYTES 524288 over MARKET_MAX_BYTES 262144. Blob text
// ceil(524288*4/3)+16 = 699067, manifest and preview 2*6*16384 = 196608, framing 4096: bound 899771.
const BOUND = 899_771;
const okBody = (pad = 0) => JSON.stringify({ manifest: baseManifest, blob: goodBlob }) + " ".repeat(pad);
const sized = (n) => okBody(n - Buffer.byteLength(okBody())); // valid JSON of exactly n bytes
const post = (t, body, headers = {}, extra = {}) =>
  t.req("/publish", {
    method: "POST",
    headers: { Authorization: `Bearer ${TOKEN[PUB]}`, "Content-Type": "application/json", ...headers },
    body,
    ...extra,
  });
const noSpend = (t, r) => {
  assert.equal(r.status, 413, r.text);
  assert.deepEqual(r.json, { error: "too_large", max: "524288" }); // the larger cap: the kind is not known yet
  assert.deepEqual(marketSql(t), [], "no market D1 statement");
  assert.equal(t.kv.size, 0, "no KV write, no rate-limit unit");
};
const chunked = (str, size, pulled) => {
  const bytes = Buffer.from(str);
  let at = 0;
  return new ReadableStream({
    pull(ctl) {
      if (at >= bytes.length) return ctl.close();
      const part = bytes.subarray(at, at + size);
      at += part.length;
      pulled.n += part.length;
      ctl.enqueue(new Uint8Array(part));
    },
  });
};

test("publish body: a declared Content-Length over the bound is a 413 too_large at once", async () => {
  const t = setup();
  noSpend(t, await post(t, "{}", { "Content-Length": "899772" }));
});

test("publish body: a stream with no Content-Length over the bound is a 413 and the read stops early", async () => {
  const t = setup();
  const pulled = { n: 0 };
  const r = await post(t, chunked(sized(BOUND + 1), 1024, pulled), {}, { duplex: "half" });
  noSpend(t, r);
  assert.ok(pulled.n <= BOUND + 1024 + 65_536, `pulled ${pulled.n}`); // bound plus one chunk (plus the stream's queue read-ahead)
  const big = { n: 0 };
  const r2 = await post(setup(), chunked("x".repeat(1_500_000), 1024, big), {}, { duplex: "half" });
  assert.equal(r2.status, 413);
  assert.ok(big.n < 1_500_000, `stopped early, pulled ${big.n}`);
});

test("publish body: a Content-Length that lies low over a larger body is the same 413", async () => {
  const t = setup();
  noSpend(t, await post(t, sized(BOUND + 1), { "Content-Length": "100" }));
});

test("publish body: the largest acceptable publish (exactly the bound) is accepted, one byte more is not", async () => {
  const t = setup();
  const a = await post(t, sized(BOUND));
  assert.equal(a.status, 200, a.text);
  assert.equal(t.log.length, 5, "session pair, owner SELECT, dupe SELECT, one batch");
  assert.deepEqual([...t.kv.keys()].sort(), ["pkg:org.example.kit:1.0.0", `rl:publish:${PUB}`]);
  const b = setup();
  noSpend(b, await post(b, sized(BOUND + 1)));
});

test("publish body: a malformed Content-Length reads as absent and a small valid body is accepted", async () => {
  for (const cl of ["abc", "-1", "1e3", "", "12 ", "0x10"]) {
    const t = setup();
    const r = await post(t, okBody(), { "Content-Length": cl });
    assert.equal(r.status, 200, `${cl}: ${r.text}`);
  }
  const t = setup();
  const bad = await post(t, "{not json");
  assert.equal(bad.status, 400);
  assert.deepEqual(bad.json, { error: "invalid_body" });
});

test("publish body: a declared Content-Length of exactly the bound is not refused by the header check", async () => {
  const t = setup();
  const r = await post(t, okBody(), { "Content-Length": "899771" });
  assert.equal(r.status, 200, r.text);
});

test("publish body: a body stream that is already locked reads as an empty body, 400 invalid_body, nothing spent", async () => {
  const t = setup();
  const body = new ReadableStream({ pull: (ctl) => ctl.close() });
  body.getReader(); // an earlier reader holds the lock
  const req = new Request("http://localhost/publish", {
    method: "POST",
    headers: { Authorization: `Bearer ${TOKEN[PUB]}`, "Content-Type": "application/json" },
    body: okBody(),
  });
  Object.defineProperty(req, "body", { value: body });
  // called directly: the harness's req() passes an init, which makes Hono rebuild the Request and drop the lock
  const res = await market.request(req, undefined, t.env, { waitUntil() {}, passThroughOnException() {}, props: {} });
  assert.equal(body.locked, true, "the lock reached the app");
  const r = { status: res.status, text: await res.text() };
  assert.equal(r.status, 400, r.text);
  assert.deepEqual(JSON.parse(r.text), { error: "invalid_body" });
  assert.deepEqual(marketSql(t), [], "no market D1 statement");
  assert.equal(t.kv.size, 0, "no KV write");
});

// #919 S1: the kit kind.
const KIT = { kind: "kit", preview: { pieces: ["a"] } };
const kindsOf = (r) => r.json.packages.map((p) => `${p.id}:${p.kind}`).sort();
async function withKit() {
  const t = setup();
  await t.publish(PUB, "com.example.theme", "1.0.0", undefined, { kind: "theme", preview: { themes: [] } });
  await t.publish(PUB, "com.example.ext");
  const r = await t.publish(PUB, "com.example.kit", "1.0.0", undefined, KIT);
  return { t, r };
}

test("kit publish: stored and answered as kind kit; an unknown kind is still an extension", async () => {
  const { t, r } = await withKit();
  assert.equal(r.status, 200);
  assert.equal(r.json.kind, "kit");
  assert.equal(t.raw.prepare(`SELECT kind FROM packages WHERE id = ?`).get("com.example.kit").kind, "kit");
  const b = await t.publish(PUB, "com.example.bogus", "1.0.0", undefined, { kind: "bogus" });
  assert.equal(b.json.kind, "extension");
});

test("browse: kind=kit lists only kits; kind=extension and no kind hide them; kits=1 adds them", async () => {
  const { t } = await withKit();
  assert.deepEqual(kindsOf(await t.req("/packages?kind=kit")), ["com.example.kit:kit"]);
  assert.deepEqual(kindsOf(await t.req("/packages?kind=extension")), ["com.example.ext:extension"]);
  assert.deepEqual(kindsOf(await t.req("/packages")), ["com.example.ext:extension", "com.example.theme:theme"]);
  assert.deepEqual(kindsOf(await t.req("/packages?kits=1")), ["com.example.ext:extension", "com.example.kit:kit", "com.example.theme:theme"]);
});

test("kit detail carries kind kit and the decoded preview", async () => {
  const { t } = await withKit();
  const d = await t.req("/packages/com.example.kit");
  assert.equal(d.json.package.kind, "kit");
  assert.deepEqual(d.json.package.preview, KIT.preview);
});

test("kit publish without a preview object is 400 kit_preview_missing: string-only body, no D1 statement, no KV put", async () => {
  for (const preview of [undefined, null, "x", 5, []]) {
    const t = setup();
    const r = await t.publish(PUB, "com.example.kit", "1.0.0", undefined, { kind: "kit", preview });
    assert.equal(r.status, 400);
    assert.equal(r.json.error, "kit_preview_missing");
    assert.ok(Object.values(r.json).every((v) => typeof v === "string"));
    assert.deepEqual(marketSql(t), []);
    assert.equal(t.kv.size, 0);
  }
});

test("kit preview over 16384 is 413 preview_too_large, string-only, no D1 or KV", async () => {
  const t = setup();
  const r = await t.publish(PUB, "com.example.kit", "1.0.0", undefined, { kind: "kit", preview: { c: "x".repeat(16_400) } });
  assert.equal(r.status, 413);
  assert.equal(r.json.error, "preview_too_large");
  assert.ok(Object.values(r.json).every((v) => typeof v === "string"));
  assert.deepEqual(marketSql(t), []);
  assert.equal(t.kv.size, 0);
});

test("a kit publish spends the same D1 statements and KV puts as an extension publish", async () => {
  const t = setup();
  assert.equal((await t.publish(PUB, "com.example.kit", "1.0.0", undefined, KIT)).status, 200);
  assert.equal(t.log.length, 5);
  assert.deepEqual([...t.kv.keys()].sort(), ["pkg:com.example.kit:1.0.0", `rl:publish:${PUB}`]);
});

// R1493-s1: an existing id never changes kind to or from "kit".
test("publish: a kind change to or from kit is 409 kind_change before any write; same-kind and theme<->extension go on", async () => {
  const kinds = (t, id) => t.raw.prepare(`SELECT kind FROM packages WHERE id = ?`).get(id).kind;
  const vers = (t, id) => t.raw.prepare(`SELECT COUNT(*) n FROM package_versions WHERE package_id = ?`).get(id).n;
  for (const [from, to] of [[{}, KIT], [KIT, {}], [{ kind: "theme", preview: { t: 1 } }, KIT], [KIT, { kind: "theme", preview: { t: 1 } }]]) {
    const t = setup();
    assert.equal((await t.publish(PUB, "com.example.x", "1.0.0", undefined, from)).status, 200);
    const kv = t.kv.size, kind = kinds(t, "com.example.x");
    const r = await t.publish(PUB, "com.example.x", "1.1.0", undefined, to);
    assert.equal(r.status, 409);
    assert.equal(r.json.error, "kind_change");
    assert.ok(Object.values(r.json).every((v) => typeof v === "string"));
    assert.equal(kinds(t, "com.example.x"), kind);
    assert.equal(t.kv.size, kv, "no KV put");
    assert.equal(vers(t, "com.example.x"), 1, "no version row");
  }
  const t = setup();
  await t.publish(PUB, "com.example.k", "1.0.0", undefined, KIT);
  assert.equal((await t.publish(PUB, "com.example.k", "1.1.0", undefined, KIT)).status, 200, "kit -> kit");
  await t.publish(PUB, "com.example.e", "1.0.0");
  assert.equal((await t.publish(PUB, "com.example.e", "1.1.0")).status, 200, "extension -> extension");
  assert.equal((await t.publish(PUB, "com.example.e", "1.2.0", undefined, { kind: "theme" })).status, 200, "extension -> theme");
});

test("a re-publish of an existing id spends the same D1 statements as before (the kind rides the owner SELECT)", async () => {
  const t = setup();
  await t.publish(PUB, "com.example.one", "1.0.0");
  t.log.length = 0;
  assert.equal((await t.publish(PUB, "com.example.one", "1.1.0")).status, 200);
  assert.equal(t.log.length, 5);
});

// #1902: bsdtar pads its gzip output with zero bytes; the stream alone is stored, hashed and served.
const zeroFilled = (n) => Buffer.concat([cleanTar("com.example.one", "1.0.0"), Buffer.alloc(n - cleanTar("com.example.one", "1.0.0").length)]);
const storedIs = async (t, gz, what) => {
  const r = await t.publish(PUB, "com.example.one", "1.0.0", Buffer.concat([gz, ...(what.pad ? [Buffer.alloc(what.pad)] : [])]));
  assert.equal(r.status, 200, `${what.name}: ${r.text}`);
  assert.deepEqual(Buffer.from(t.kv.get("pkg:com.example.one:1.0.0")), gz, `${what.name}: stored exactly the gzip stream`);
  assert.equal(r.json.sha256, createHash("sha256").update(gz).digest("hex"), what.name);
};

test("a gzip stream followed by zero padding is accepted and stored trimmed", async () => {
  const gz = gzipSync(cleanTar("com.example.one", "1.0.0"));
  for (const pad of [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 2821]) await storedIs(setup(), gz, { name: `pad ${pad}`, pad });
});

test("a gzip whose ISIZE ends in 0x00 is accepted with and without padding", async () => {
  for (const size of [65536, 4096]) {
    const gz = gzipSync(zeroFilled(size));
    assert.equal(gz[gz.length - 1], 0, `ISIZE ${size} ends in a zero byte`);
    for (const pad of [0, 1, 7, 2821]) await storedIs(setup(), gz, { name: `isize ${size} pad ${pad}`, pad });
  }
});

test("a non-zero byte after the gzip stream is refused as not_gzip", async () => {
  const gz = gzipSync(cleanTar("com.example.one", "1.0.0"));
  for (const tail of [[1], [0, 1], [1, 0, 0], [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0]]) {
    const t = setup();
    const r = await t.publish(PUB, "com.example.one", "1.0.0", Buffer.concat([gz, Buffer.from(tail)]));
    assert.equal(r.status, 400, tail.join());
    assert.equal(r.json.error, "not_gzip", tail.join());
    assert.equal(t.kv.size, 0);
  }
});

test("gunzipPadded: an unpadded stream is returned as given, a bad one is bad", async () => {
  const gz = gzipSync(cleanTar("com.example.one", "1.0.0"));
  const r = await gunzipPadded(gz, 1 << 20);
  assert.ok(typeof r !== "string" && r.gz.length === gz.length);
  assert.equal(await gunzipPadded(Buffer.alloc(20), 1 << 20), "bad");
  assert.equal(await gunzipPadded(gz, 100), "too_large");
});

// QA f1: the pick must not trust the inflater to refuse a gzip cut inside its trailer (workerd may accept it).
test("gunzipPadded: a lenient inflater cannot make it accept a stream cut inside the trailer", async () => {
  const lenient = async (gz) => {
    try { return new Uint8Array(inflateRawSync(gz.subarray(10))); } catch { return "bad"; }
  };
  const gz = gzipSync(zeroFilled(65536));
  assert.equal(gz[gz.length - 1], 0);
  for (const pad of [0, 7]) {
    const r = await gunzipPadded(Buffer.concat([gz, Buffer.alloc(pad)]), 1 << 20, lenient);
    assert.ok(typeof r !== "string", `pad ${pad}`);
    assert.equal(r.gz.length, gz.length, `pad ${pad}: the full stream, trailer included`);
  }
});

// #2541: a kit has its own caps: packed MARKET_KIT_MAX_BYTES (default 524288), unpacked 2 MiB (the app installs
// Marketplace kits up to 4 MiB, KitStore.marketByteCap). Extensions keep 262144 packed, 8x that unpacked.
const KIT_MAX = 524_288;
const EXT_MAX = 262_144;
// One member of incompressible bytes: the gzip is about `n` bytes and the tar about `n` too.
const noiseGz = (n) => {
  let s = 7;
  const data = Buffer.alloc(n);
  for (let i = 0; i < n; i++) data[i] = (s = (Math.imul(s, 1103515245) + 12345) & 0x7fffffff) >>> 23;
  return gzipSync(tar([{ name: "./", type: "5" }, { name: "./kit.toml", data: 'id = "com.example.kit"\n' }, { name: "./big.bin", data }]));
};
const spentNothing = (t, what) => {
  assert.deepEqual(marketSql(t), [], `${what}: no market D1 statement`);
  assert.equal(t.kv.size, 0, `${what}: no KV write`);
};

test("kit caps: a kit packed between 256 KB and the kit cap publishes; the same bytes as an extension are 413 with the extension max", async () => {
  const gz = noiseGz(300_000);
  assert.ok(gz.length > EXT_MAX && gz.length < KIT_MAX, `fixture packs to ${gz.length}`);
  const t = setup();
  const r = await t.publish(PUB, "com.example.kit", "1.0.0", gz, KIT);
  assert.equal(r.status, 200, r.text);
  assert.equal(r.json.kind, "kit");
  assert.equal(t.kv.get("pkg:com.example.kit:1.0.0").length, gz.length, "stored whole");
  for (const extra of [{}, { kind: "theme", preview: { t: 1 } }]) {
    const e = setup();
    const x = await e.publish(PUB, "com.example.ext", "1.0.0", gz, extra);
    assert.equal(x.status, 413, x.text);
    assert.deepEqual(x.json, { error: "too_large", max: String(EXT_MAX) }, JSON.stringify(extra));
    spentNothing(e, JSON.stringify(extra));
  }
});

test("kit caps: a kit over the kit packed cap is 413 naming the kit max, at the encoded and the decoded check", async () => {
  const gzipish = (n) => Buffer.concat([Buffer.from([0x1f, 0x8b]), Buffer.alloc(n - 2)]);
  // KIT_MAX + 1 decoded bytes pass the base64 length bound (ceil(KIT_MAX*4/3)+16) and meet the byte check;
  // a real gzip well over the cap meets the base64 length bound first.
  for (const [what, blob] of [["decoded", gzipish(KIT_MAX + 1)], ["encoded", noiseGz(KIT_MAX + 20_000)]]) {
    assert.ok(blob.length > KIT_MAX, what);
    const t = setup();
    const r = await t.publish(PUB, "com.example.kit", "1.0.0", blob, KIT);
    assert.equal(r.status, 413, `${what}: ${r.text}`);
    assert.deepEqual(r.json, { error: "too_large", max: String(KIT_MAX) }, what);
    spentNothing(t, what);
  }
  // Exactly the cap is not refused by the packed checks (it is not a gzip, so it ends at not_gzip).
  const t = setup();
  const r = await t.publish(PUB, "com.example.kit", "1.0.0", gzipish(KIT_MAX).fill(0, 0, 1), KIT);
  assert.equal(r.status, 400, r.text);
  assert.deepEqual(r.json, { error: "not_gzip" });
});

test("kit caps: a kit that inflates past 2 MiB is 413 with the kit's own text; just under it publishes", async () => {
  // 3 MiB unpacked: over the kit cap but under 8x the kit packed cap (4 MiB), so the kit cap is what refuses it.
  for (const [n, ok] of [[3 << 20, false], [(2 << 20) - 64 * 1024, true]]) {
    const gz = gzipSync(tar([{ name: "./", type: "5" }, { name: "./big.lua", data: Buffer.alloc(n) }]), { level: 9 });
    assert.ok(gz.length < EXT_MAX, `fixture packs to ${gz.length}`);
    const t = setup();
    const r = await t.publish(PUB, "com.example.kit", "1.0.0", gz, KIT);
    if (ok) {
      assert.equal(r.status, 200, `${n}: ${r.text}`);
      continue;
    }
    assert.equal(r.status, 413, r.text);
    assert.deepEqual(r.json, { error: "The kit is too large to publish once unpacked (2048 KB max)." });
    spentNothing(t, "unpacked");
  }
});

test("kit caps: a kit with too many files names the kit in the refusal", async () => {
  const t = setup();
  const r = await t.publish(PUB, "com.example.kit", "1.0.0", gzipSync(tar(files(CAP + 1))), KIT);
  assert.equal(r.status, 400, r.text);
  assert.deepEqual(r.json, { error: "The kit has too many files to publish (1000 max)." });
  spentNothing(t, "too many");
});

test("kit caps: MARKET_KIT_MAX_BYTES sets the kit cap and the body bound; MARKET_MAX_BYTES still sets the extension one", async () => {
  const gz = noiseGz(300_000);
  const t = setup();
  t.env.MARKET_KIT_MAX_BYTES = "280000";
  const r = await t.publish(PUB, "com.example.kit", "1.0.0", gz, KIT);
  assert.equal(r.status, 413, r.text);
  assert.deepEqual(r.json, { error: "too_large", max: "280000" });
  const big = setup();
  big.env.MARKET_MAX_BYTES = "400000";
  big.env.MARKET_KIT_MAX_BYTES = "100000";
  assert.equal((await big.publish(PUB, "com.example.ext", "1.0.0", gz)).status, 200, "the extension cap reads its own variable");
  // The body bound follows the larger of the two: a declared length past the default bound reads 413 with that max.
  const b = setup();
  b.env.MARKET_MAX_BYTES = "100000";
  const h = await post(b, "{}", { "Content-Length": String(BOUND + 1) });
  assert.equal(h.status, 413, h.text);
  assert.deepEqual(h.json, { error: "too_large", max: String(KIT_MAX) });
});
