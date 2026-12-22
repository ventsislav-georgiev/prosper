// Types for the D1 side of the emergency channel (kept .mjs so `node --test` runs it raw).
import type { PushDeps } from "./pushStore.mjs";

export type ChannelDeps = PushDeps & {
  kv: KVNamespace;
  sign: (message: string) => Promise<string>; // base64url Ed25519 (signDetached)
};
export type ChannelResult = { status: 200 | 201 | 400 | 403 | 409 | 429 | 503; body: Record<string, unknown> };

export function sendMessage(deps: ChannelDeps, email: string, tokenHash: string, body: unknown): Promise<ChannelResult>;
export function postMessage(deps: ChannelDeps, email: string, tokenHash: string, body: unknown): Promise<ChannelResult>;
export function pull(deps: ChannelDeps, email: string, tokenHash: string, body: unknown): Promise<ChannelResult>;
export function enroll(deps: ChannelDeps, email: string, tokenHash: string, body: unknown): Promise<ChannelResult>;
export function feed(deps: ChannelDeps, email: string, query: Record<string, string | undefined>): Promise<ChannelResult>;
export function listMacs(deps: ChannelDeps, email: string): Promise<ChannelResult>;
export function armWake(deps: ChannelDeps, email: string, wakeId: string | null): Promise<boolean>;
export function channelPurgeStatements(db: D1Database, now: number): D1PreparedStatement[];
