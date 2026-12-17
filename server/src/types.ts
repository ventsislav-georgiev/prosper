import type { Context, MiddlewareHandler } from "hono";

export type Bindings = {
  DB: D1Database;
  KV: KVNamespace;
  MARKET_ARCHIVES: R2Bucket; // #2634: Marketplace "native" archives, keyed "native/<sha256>"

  // Secrets (set via `wrangler secret put …`)
  RESEND_API_KEY: string;
  SUPPORTER_SIGNING_JWK: string; // Ed25519 private key as a JWK JSON string
  LEMONSQUEEZY_WEBHOOK_SECRET: string;
  GITHUB_WEBHOOK_SECRET: string;
  // APNs auth key (live session status). Optional: unset = pushes are skipped.
  APNS_KEY_P8?: string; // the .p8 file contents (PKCS#8 PEM, P-256)
  APNS_KEY_ID?: string;
  APNS_TEAM_ID?: string;

  // Vars (wrangler.jsonc)
  EMAIL_FROM: string;
  APP_BASE_URL: string;
  MAGIC_LINK_TTL_SECONDS?: string;
  SUPPORTER_TOKEN_TTL_DAYS?: string;
  SESSION_TTL_DAYS?: string;
  DEVICE_LIMIT?: string;
  SYNC_MAX_BYTES?: string;
  MARKET_MAX_BYTES?: string;
  MARKET_KIT_MAX_BYTES?: string; // packed cap for kind "kit"; default 524288
  MARKET_NATIVE_MAX_BYTES?: string; // #2634: archive cap for kind "native"; default 67108864 (64 MiB)
  // #2634/#2656: the authors whose native builds may be published: the signed manifest's "owner", matched against
  // this comma-separated list, trimmed, case-insensitive. Unset or empty = closed to every author (deliberately not
  // in wrangler.jsonc vars).
  MARKET_NATIVE_PUBLISHERS?: string;
  // #2656: the build pipeline's bearer for POST /market/publish/native (wrangler secret). Unset = closed (401).
  MARKET_BUILD_TOKEN?: string;
  // #2656: the market build key's raw 32-byte Ed25519 public key, base64url (a var). Unset or malformed = every
  // native publish is refused (503 native_publish_unconfigured).
  MARKET_BUILD_PUBKEY?: string;
  APNS_TOPIC?: string; // bundle id; falls back to "eu.illegible.prosperios"
  PUSH_CRON_BUDGET?: string; // subrequests (APNs + D1) per live-status cron run; default 44
};

export type Variables = {
  email: string;
  tokenHash: string; // sha256 of the session Bearer (sessions.token_hash)
};

export type Env = { Bindings: Bindings; Variables: Variables };
export type Ctx = Context<Env>;
export type Middleware = MiddlewareHandler<Env>;

// Status only — features are no longer gated. "supporter" is a cosmetic badge
// (and a name in the About list) granted to anyone who's chipped in.
export type Status = "free" | "supporter";
