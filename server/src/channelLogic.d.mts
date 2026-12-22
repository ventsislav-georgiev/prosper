// Types for the pure channel rules (kept .mjs so `node --test` runs it raw).
export type Dir = "down" | "up";
export type DownKind = "send" | "list_request";
export type UpKind = "receipt" | "reply" | "prompt" | "sessions";
export type MessageRequest = { mac_id: string; kind: DownKind | UpKind; client_id: string; body_json: string; ref: string | null };
export type Parsed<T> = { value: T; error?: undefined } | { error: string; value?: undefined };
export type MessageRow = {
  email: string;
  mac_id: string;
  dir: Dir;
  seq: number;
  id: string;
  kind: string;
  client_id: string;
  body_json: string;
  relay_sig: string | null;
  state: string;
  created_at: number;
  purge_at: number;
};
export type Envelope = {
  v: number;
  id: string;
  seq: number;
  dir: Dir;
  kind: string;
  mac_id: string;
  email: string;
  client_id: string;
  created_at: number;
  body_json: string;
  relay_sig?: string | null;
  state?: string;
};
export type AlertText = { body: string; sound: boolean };

export const PROTOCOL_V: number;
export const MAX_TEXT_BYTES: number;
export const MAX_BODY_JSON: number;
export const MAX_SESSION_NAME: number;
export const MAX_DETAIL: number;
export const MAX_SESSION_ROWS: number;
export const MAX_LINES: number;
export const PURGE_S: number;
export const PULL_MAX: number;
export const FEED_MAX: number;
export const FEED_DEFAULT: number;
export const SEND_LIMIT: number;
export const SEND_WINDOW_S: number;
export const POST_LIMIT: number;
export const POST_WINDOW_S: number;
export const WAKE_LIMIT: number;
export const WAKE_TTL_S: number;
export const DOWN_KINDS: DownKind[];
export const UP_KINDS: UpKind[];
export const RECEIPT_STATUSES: string[];
export const VIAS: string[];
export const MAC_ID_RE: RegExp;
export const CLIENT_ID_RE: RegExp;
export const MESSAGE_ID_RE: RegExp;

export function textOk(s: unknown): boolean;
export function checkDownBody(kind: string, body: Record<string, unknown>): string | null;
export function checkUpBody(kind: string, body: Record<string, unknown>): { ref: string | null } | { error: string };
export function parseSendRequest(b: unknown): Parsed<MessageRequest>;
export function parsePostRequest(b: unknown): Parsed<MessageRequest>;
export function parseEnroll(b: unknown): Parsed<{ mac_id: string; enabled: boolean; wake_id: string | null }>;
export function parsePull(b: unknown): Parsed<{ mac_id: string; after: number }>;
export function parseFeedQuery(
  q: Record<string, string | undefined>,
): Parsed<{ mac_id: string; after_up: number; after_down: number; limit: number }>;
export function sha256Hex(s: string): Promise<string>;
export function relayCanonical(m: {
  email: string;
  mac_id: string;
  id: string;
  seq: number;
  created_at: number;
  kind: string;
  client_id: string;
  body_json: string;
}): Promise<string>;
export function downDecision(g: unknown): { status: 403 | 409; error: string } | null;
export function macDecision(g: unknown): { status: 403 | 409; error: string } | null;
export function alertText(kind: string, body: Record<string, unknown>): AlertText | null;
export function channelAlertPayload(macId: string, macName: string, id: string, text: AlertText): unknown;
export function envelope(r: MessageRow): Envelope;
