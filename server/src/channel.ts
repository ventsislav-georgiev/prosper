import { Hono } from "hono";
import type { Ctx, Env } from "./types";
import { requireSession } from "./middleware";
import { pushDeps } from "./push";
import { signDetached } from "./jwt";
import { readBody } from "./pushLogic.mjs";
import {
  enroll,
  feed,
  listMacs,
  postMessage,
  pull,
  sendMessage,
  type ChannelDeps,
  type ChannelResult,
} from "./channelStore.mjs";

// Prosper Remote emergency channel (#2775, design #2774): the phone sends instructions to one of the
// account's Macs, the Mac pulls them over plain HTTPS and posts receipts, replies, prompts and its
// session list back. Every route takes the requireSession Bearer; the email always comes from the
// session. Logic: channelLogic.mjs (pure) and channelStore.mjs (D1), unit-tested under node --test.

const deps = (c: Ctx): ChannelDeps => ({
  ...pushDeps(c),
  kv: c.env.KV,
  sign: (message) => signDetached(c.env.SUPPORTER_SIGNING_JWK, message),
});

const reply = (c: Ctx, r: ChannelResult) => c.json(r.body, r.status, { "cache-control": "no-store" });

type BodyHandler = (deps: ChannelDeps, email: string, tokenHash: string, body: unknown) => Promise<ChannelResult>;

const withBody = (h: BodyHandler) => async (c: Ctx) => {
  const b = await readBody(c.req.raw); // capped at 32 KB before the JSON parse
  if (b.tooLarge) return c.json({ error: "payload_too_large" }, 413);
  return reply(c, await h(deps(c), c.get("email"), c.get("tokenHash"), b.value));
};

export const channel = new Hono<Env>();
channel.post("/send", requireSession, withBody(sendMessage));
channel.post("/post", requireSession, withBody(postMessage));
channel.post("/pull", requireSession, withBody(pull));
channel.post("/enroll", requireSession, withBody(enroll));
channel.get("/feed", requireSession, async (c) => reply(c, await feed(deps(c), c.get("email"), c.req.query())));
channel.get("/macs", requireSession, async (c) => reply(c, await listMacs(deps(c), c.get("email"))));
