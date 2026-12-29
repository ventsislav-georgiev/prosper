// Types for the D1 side of live session status (kept .mjs so `node --test` runs it raw).
import type { ApnsPush, ApnsResult, TokenRow } from "./pushLogic.mjs";

export type PushDeps = {
  db: D1Database;
  send: (p: ApnsPush) => Promise<ApnsResult>;
  now: () => number;
  defer: (p: Promise<unknown>) => void;
  budget?: number; // subrequests per cron run (APNs + D1), default 44
};
export type RouteResult =
  | { status: 204 }
  | { status: 400 | 403 | 429 | 503; error: string }
  | { status: 409; error: "stale_seq"; seq: number };

export function deliver(
  deps: PushDeps,
  pushes: ApnsPush[],
  alsoDrop?: TokenRow[],
  also?: (results: ApnsResult[]) => D1PreparedStatement[],
): Promise<ApnsResult[]>;
export function putToken(deps: PushDeps, email: string, body: unknown, tokenHash: string): Promise<RouteResult>;
export function deleteTokens(deps: PushDeps, email: string, body: unknown): Promise<RouteResult>;
export function postSessions(deps: PushDeps, email: string, body: unknown): Promise<RouteResult>;
export function runCron(deps: PushDeps): Promise<void>;
export const END_MAX: number;
export function purgeMac(deps: PushDeps, email: string, macId: string, extra?: D1PreparedStatement[]): Promise<void>;
export function purgeAccount(deps: PushDeps, email: string, extra?: D1PreparedStatement[]): Promise<void>;
export function logout(deps: PushDeps, tokenHash: string): Promise<void>;
export function purgeMacStatements(db: D1Database, email: string, macId: string): D1PreparedStatement[];
export function purgeAccountStatements(db: D1Database, email: string): D1PreparedStatement[];
export function logoutStatements(db: D1Database, tokenHash: string, now?: number): D1PreparedStatement[];
export function sessionCleanupStatements(db: D1Database, now: number): D1PreparedStatement[];
export function channelAlert(
  deps: PushDeps,
  email: string,
  payload: unknown,
  collapseId: string,
  priority?: 5 | 10,
  expiration?: number,
): Promise<ApnsResult[]>;
export function signedOutStatements(
  db: D1Database,
  where: (alias: string) => string,
  binds: unknown[],
  now: number,
): D1PreparedStatement[];
export function signedOutAlert(deps: PushDeps, email: string, macId: string, now: number): Promise<void>;
export function macTokenStatement(db: D1Database, tokenHash: string, email: string, now: number): D1PreparedStatement;
