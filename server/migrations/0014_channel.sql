-- Prosper Remote emergency channel (#2775, design #2774 sections 5 and 14). Only adds tables.
-- Every row is scoped by the session email; see src/channel.ts and src/channelStore.mjs.
-- Operator rulings 2026-12-22: no origin_sig and no channel_keys (sign-in only), no expires_at
-- (a pending send waits until pulled, up to purge_at).

-- One message, either direction. dir: down (phone -> Mac: send, list_request) | up (Mac -> phone:
-- receipt, reply, prompt, sessions). seq is per (email, mac_id, dir), assigned in the INSERT.
-- body_json is stored byte for byte; relay_sig (down only) is NULL until signed, and a pull never
-- serves an unsigned row. A down row's state is not stored: seq <= channel_macs.pull_cursor is
-- pulled, above it pending (section 14: a pull that moves the cursor writes one row).
-- purge_at = created_at + 7 days; the daily cron deletes, and every read filters purge_at > now.
CREATE TABLE IF NOT EXISTS channel_messages (
  email      TEXT NOT NULL,
  mac_id     TEXT NOT NULL,
  dir        TEXT NOT NULL,
  seq        INTEGER NOT NULL,
  id         TEXT NOT NULL,
  kind       TEXT NOT NULL,
  client_id  TEXT NOT NULL,
  body_json  TEXT NOT NULL,
  relay_sig  TEXT,
  created_at INTEGER NOT NULL,
  purge_at   INTEGER NOT NULL,
  PRIMARY KEY (email, mac_id, dir, seq)
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_channel_client ON channel_messages(email, mac_id, dir, client_id);
CREATE UNIQUE INDEX IF NOT EXISTS idx_channel_id ON channel_messages(id);
CREATE INDEX IF NOT EXISTS idx_channel_purge ON channel_messages(purge_at);

-- A Mac enrolled for the channel. mac_token_hash = sha256 of the Bearer it enrolled with: only that
-- Bearer pulls and posts for the Mac, and it can never send a down message. pull_cursor = the highest
-- down seq the Mac acknowledged (a pull's after, never past the head). last_pull is written at most
-- once a minute. down_seq / up_seq = the highest seq the purge saw, so a seq is never reused after
-- its rows are gone.
CREATE TABLE IF NOT EXISTS channel_macs (
  email          TEXT NOT NULL,
  mac_id         TEXT NOT NULL,
  enabled        INTEGER NOT NULL,
  wake_id        TEXT,
  mac_token_hash TEXT NOT NULL,
  last_pull      INTEGER,
  pull_cursor    INTEGER NOT NULL DEFAULT 0,
  down_seq       INTEGER NOT NULL DEFAULT 0,
  up_seq         INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (email, mac_id)
);
CREATE INDEX IF NOT EXISTS idx_channel_macs_token ON channel_macs(mac_token_hash);

-- Every Bearer a Mac signed in with (written on /activate and /channel/enroll): such a Bearer never
-- sends a down message (403 not_a_phone), whatever devices or channel_macs say later. Deleted only
-- by that session's logout, and by account deletion; a device deletion keeps it.
CREATE TABLE IF NOT EXISTS channel_mac_tokens (
  token_hash TEXT PRIMARY KEY,
  email      TEXT NOT NULL,
  created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_channel_mac_tokens_email ON channel_mac_tokens(email);
