# Remote frames protocol, version 1.1

This is the wire contract between a remote-terminal **server** (Prosper's `DchSessionServer`
today, `dch serve` later) and its **clients** (the Prosper iPhone app, `dch` as a client). It
describes what Prosper's server does as of v2.174.0 (#776: the 0x08 keys `server`, `os`,
`name` and `proto`, and this document), #800 (the `create` and `paste_image` ops), #838 (the
`ctl` op, 1.1) and #841 (the 1.1 amendment of 2026-11-10, dch serve 1.42.0's ctl connection rules). The code is in `app/Sources/ProsperApp/Server/DchConnection.swift` (`DchFrame`,
`DchConnection`), `DchCtl.swift` and `DchSessionServer.swift`.

The conformance set in [`golden/`](golden/) runs against any server: see
[Golden frames](#golden-frames).

## Transport and trust

- Plain TCP, port 8771, IPv4 only. No TLS, no tokens, no pairing: Tailscale is the trust
  boundary. Prosper speaks the same frames inside TLS on 8772 too: see [Port 8772](#port-8772-the-same-frames-inside-tls).
- Both servers set TCP_NODELAY on every accepted connection (dch serve: v1.58.0 remote.c :2445, called from serve.c :2480; Prosper since #888); a client should set it too.
- Prosper binds the first IPv4 address in 100.64.0.0/10 it finds on any interface, which is
  Tailscale's on a normal Mac. With none it does not listen (it retries with backoff); it never
  falls back to a wider address. That range is not Tailscale's alone: see
  [M10](#known-gaps). No IPv6 in 1.0.
- Prosper drops every peer whose address is not an IPv4 address in 100.64.0.0/10, IPv6
  included, before it reads a byte (the client sees a close).
- Prosper then lets in only the host owner's own devices: the owner check (#777, see
  [Decided defaults](#decided-defaults-for-dch-serve)), also before it reads a byte.
- TCP keepalive on every accepted connection, so a peer gone without a FIN (asleep, off the
  network) is dropped and what it held is freed. `dch serve` probes after 15 s idle, every 5 s, 3
  times: about 30 s (remote.c:2435-2465, serve.c:2476-2480@v1.58.0; a dead peer's idle `--follow`
  held a subscriber slot). Prosper probes after 120 s, every 10 s, 4 times: about 160 s, a
  deliberate difference (#767, kept in #885): each probe wakes the phone's radio, and Prosper
  holds no slot a dead peer could keep from another (no connection slots; the `--xray --follow` cap
  is per device and a third follow cuts that device's oldest, #1556, see [0x30 ctl](#0x30-ctl-gate-ctl)),
  and the newest attach to a session retires the older connections to it at once.
- A server must never bind a wider address than its Tailscale one on its own; `dch serve`
  binds another only when its operator names it (`--bind`). See
  [Decided defaults](#decided-defaults-for-dch-serve) for the rules `dch serve` follows.

### Port 8772: the same frames inside TLS

Prosper only (#3274). `dch serve` has no such port and never sends `tls`. 8771 stays as it is.

- **Same server, same bytes.** 8772 is a second listener on the same address. Framing, `ops`, limits, TCP options, the
  peer range and the owner check are those of 8771, and a refused peer is closed before a TLS handshake. The two listeners
  come and go each for itself: either can be up without the other. One exception (#3254): the word `signin_passkey` and its frame
  [0x36](#0x36-signin-gate-signin_passkey) are on 8772 alone.
- **TLS 1.3 only**, both as the lowest and the highest version. The server offers no session resumption and no tickets,
  has early data off, and asks for no client certificate.
- **The Mac's own key.** The server shows one self-signed certificate around a P-256 key that stays on this Mac. Its
  name, serial number and dates are the same on every Mac and mean nothing.
- **`tls` in 0x18** is the hash of that key: SHA-256 over the 65 bytes of the uncompressed public point (`0x04`, X, Y; not
  over the certificate and not over its SubjectPublicKeyInfo), in base64url (`-` and `_`) without `=`: always 43 characters.
  It is no secret.
- **When it is there:** only while the 8772 listener is ready, in the replies on both ports. It is absent while the key is
  being fetched, while the port is taken or the listener waits or failed, when the key is gone and a person has to
  decide, and always in a build without Prosper's keychain group, which has no key and never opens 8772.

How a client checks, on **every** connection to 8772 and before it sends a frame:

1. It allows TLS 1.3 only and uses no resumption (a resumed connection shows no certificate), no early data (it can be
   replayed) and no client certificate.
2. It takes the public key of the certificate the server showed, makes the hash as above and compares all 43 characters
   with the one it holds. Nothing else counts: no name, no date, no chain, no trust store.
3. When they differ, or the key is not a P-256 key or cannot be read, it closes and sends nothing.

What a client does with the value in 0x18:

| `tls` | Client holds no hash for this host | Client holds one |
|---|---|---|
| missing | stays on 8771: an older Prosper, `dch serve`, or 8772 is not ready | keeps its hash and does not go back to 8771; 8772 is tried again later |
| 43 characters of base64url | may dial 8772, and keeps the hash only after a connection there showed that very key | the same hash: nothing to do. Another one: never taken over by itself; a person decides |
| anything else | as missing | as missing |

A reply on 8771 is not proof of anything: the hash in it is worth what the network is worth. A client that does not know
the key `tls` ignores it, as any unknown key.

## Versioning

- The server states its version in the 0x08 reply as `proto`: `"<major>.<minor>"`, decimal.
  This document is `1.1`.
- Changes: 1.1 (#838, with dch #114 / dch 1.41.0) adds the `ctl` op, frames 0x30-0x33 (see
  [0x30 ctl](#0x30-ctl-gate-ctl)), the `ctl-cancel` op (frame 0x34) and the `xray` op for ctl's
  `--xray`. A client tells a server that serves them by `ctl`, `ctl-cancel` and `xray` in `ops`,
  never by `proto`.
- **1.1 amendment, 2026-11-10** (#841, with dch #118 / dch 1.42.0): the ctl connection rules of
  `dch serve` 1.42.0, still `proto` `"1.1"`. A 0x30 while the connection's ctl runs gets the coded
  `0x13 {"code": "busy", ...}` and nothing closes; a 0x30 on an attached or watch connection (or
  beside a Mac-only request in flight) gets `ctl needs its own connection` and nothing closes either;
  every other refused 0x30 is a 0x13 and then the FIN. A ctl connection (running or warm) takes only
  0x08, 0x03, 0x30 and 0x34: any other frame `dch serve` reads whole (0x01-0x09, 0x2e) is refused,
  then the FIN; anything else (0x10, 0x0a, a type it does not serve) is dropped unread. A 0x34 ends
  the ctl with `{"exit": 2, "why": "cancel"}` and forwards nothing after it, and a close ends it the
  same way with no frame; the request ends at dch's reap. Both send SIGTERM, then SIGKILL to the
  group if dch has not exited: after **660 s** for `--say`, `--stop`, `--revive` and `--run`, after
  **2 s** for every other verb (see [the grace](#the-sigkill-grace)). See
  [0x30 ctl](#0x30-ctl-gate-ctl). An amendment, not 1.2: `dch serve` 1.42.0 speaks these rules as
  `"1.1"` (serve.c's hello), a client gates 0x34 and a second 0x30 on the `ctl-cancel` token, and
  the only added key (`code` on the busy 0x13) is optional to a client.
- **1.1 amendment, 2026-11-12** (Prosper #877, with dch #115 / dch 1.52.0): 0x11 rows may carry
  `cwd`, and 0x01/0x02 refuse a name starting with `-` before anything runs. Still `proto` `"1.1"`
  (dch serve 1.54.0's hello): an optional key an older client ignores, and a refusal `dch serve`
  already gave. Prosper before #877 ran dch with such a name, so an existing session whose name
  starts with `-` attached there; now it is refused before anything runs, as on `dch serve`. Also (Prosper #879, with
  dch #167 / dch 1.55.0): `name_ok` refuses the bidi marks U+200E, U+200F, U+061C and the line and
  paragraph separators U+2028, U+2029 too, so a name holding one gets `invalid session name` (0x01,
  0x02, every ctl name) and 0x04/0x06 run no dch for it.
- **1.1 amendment, 2026-12-28** (Prosper #3176): 0x11 rows may carry `group` and `group_manual`, the
  two keys `dch serve` sends already (serve.c:529-537 at f815d43). Still `proto` `"1.1"`: optional keys
  an older client ignores.
- **1.1 amendment, 2026-12-29** (Prosper #3188): 0x11 rows may carry `block`, the key of dch's own
  `--ls-json`. Still `proto` `"1.1"`: an optional key an older client ignores.
- **1.1 amendment, 2026-12-30** (Prosper #3342): 0x11 rows may carry `claude_foreground` and `state_reason`, the two keys
  `dch serve` sends already (dch #961). Still `proto` `"1.1"`: optional keys an older client ignores.
- **1.1 amendment, 2026-12-29** (Prosper #3274): 0x18 may carry `tls`, and the same frames are served inside TLS on
  [port 8772](#port-8772-the-same-frames-inside-tls). Still `proto` `"1.1"`: an optional key an older client ignores.
- **1.1 amendment, 2026-12-30** (Prosper #3319, with dch #960, #963, #969): Prosper too serves `dch serve` 1.310.0's ops
  `ctl-manage`, `ctl-files` and `ctl-tail`, each only while the dch its ctl runs has it (see
  [the served verbs](#0x30-ctl-gate-ctl)). Still `proto` `"1.1"`: new `ops` names, which an older client ignores.
- **1.1 amendment, 2026-12-30** (Prosper #3309 as the client, #3320 as the server; dch #962, #967, #968): a 0x30 may carry
  `"stdin": N`, and exactly N bytes follow it in 0x38 frames (see [a ctl with input](#a-ctl-with-input-0x38)): `ctl-put`
  (`--put-file`) and `ctl-stdin` (`--spawn --say-stdin`). Prosper serves both as `dch serve` 1.310.0. Still `proto` `"1.1"`:
  new `ops` names and a frame a client sends only where they are listed.
- **1.1 amendment, 2026-12-30** (Prosper #3311, with dch #975): Prosper serves `ctl-groups`: `--group-rename` and
  `--group-edit` on a 0x30 change its own list of groups ([a group of this Mac](#a-group-of-this-mac)); a `dch serve` never
  lists it. Still `proto` `"1.1"`: a new `ops` name, which an older client ignores.
- **1.1 amendment, 2026-12-30** (Prosper #3334, with dch #979, #981, #982): `ctl-tell` (`--tell`, a text into a session's own
  inbox, once per id), `ctl-interrupt` (`--interrupt`, one Escape, never into an open prompt) and `xray-recent` (`--recent` on
  `--xray`). Prosper serves them as `dch serve` 1.315.0 and 1.316.0. Still `proto` `"1.1"`: new `ops` names.
- **1.1 amendment, 2026-12-31** (Prosper #3254): [0x36 signIn](#0x36-signin-gate-signin_passkey) and its word `signin_passkey`, on port 8772
  only; no build lists it yet. Still `proto` `"1.1"`: a new frame and a new `ops` name.
- **1.1 amendment, 2027-01-01** (Prosper #3516): [0x39 web](#0x39-web-gate-web_blocks-web_carry) with its words `web_blocks` and `web_carry`, and 0x3a webEnd. Still `proto`
  `"1.1"`: new frames and new `ops` names.
- **1.1 amendment, 2027-01-01** (Prosper #3519): `look` of 0x39 with its word `web_look`, and [0x3b webPicture](#0x3b-webpicture-gate-web_look), on port 8772 only. Off in
  every build until the Mac has a switch for it. Still `proto` `"1.1"`.
- **1.1 amendment, 2027-01-01** (Prosper #3520): [`act`](#act-of-0x39-gate-web_look) of 0x39, under the same word `web_look`. No Mac has listed the word before, so none has it
  without `act`. Still `proto` `"1.1"`.
- **1.1 amendment, 2027-01-01** (Prosper #3672): a `tap` is pressed only while the page is as in its picture, and the reply `stale` can have `taken`: a new optional key. Still
  `proto` `"1.1"`.
- **1.1 amendment, 2027-01-02** (Prosper #3669, with dch 1.320.0): `ctl-say-stdin` (`--say --say-stdin`, a message's text as input, in no argv) and `ctl-revive-model`
  (`--model` and `--effort` with `--revive`). Prosper serves both as `dch serve` 1.320.0, each in one exact form. Still `proto` `"1.1"`: new `ops` names.
- A minor bump only adds: new optional keys, new frames, new `ops` names. A client ignores
  keys and `ops` it does not know.
- A major bump breaks. A client that reads a newer major than its own refuses the host
  (shows it as unsupported and sends nothing else); the phone does so since TestFlight
  build 162 (Q5). A 0x08 reply with no `proto` is a pre-#776 Prosper, which is 1.0.
- A client states its own version in the 0x08 request as `{"proto": "<major>.<minor>"}`; the
  phone sends `{"proto": "1.0"}` since TestFlight build 162 (Q1). `dch serve` answers a newer
  major than its own with 0x13 instead of 0x18. Prosper ignores the request payload, so it
  refuses nobody (see [M2](#known-gaps)). A request with no `proto` (an empty payload, an older
  phone) is 1.0.

## Framing

Every frame, in both directions:

```
+--------+----------------------+-------------------+
| type   | length               | payload           |
| 1 byte | u32, big-endian      | `length` bytes    |
+--------+----------------------+-------------------+
```

- Control payloads are UTF-8 JSON (an object or an array, per frame). An empty payload is
  length 0. A server must accept a JSON request as length 0, `{}` or the documented object,
  as each frame below says.
- Data payloads (0x10, 0x19, 0x0a, 0x31, 0x32, 0x38) are raw bytes.
- Frames may arrive split across TCP reads or several to a read; both sides reassemble.
- **Send limit: 8 MiB** (`8 << 20`) per frame, the phone's `ProsperTransport.maxFrame`. The
  phone closes the connection on a longer length prefix. Prosper enforces this on the frames
  that can grow (libraryResp, clipboardResp, clipboardItem's data chunks of 1 MiB); a pty 0x10
  frame is at most 32 KiB of output. Prosper does not check it on every frame: see
  [Known gaps and open questions](#known-gaps-and-open-questions) (M1).
- **Receive guard: 256 MiB** (`256 << 20`). A length prefix over it is garbage: the server
  closes the connection and reads nothing more from it. A length of exactly 256 MiB is
  accepted. Prosper sends `0x13 {"message": "frame too large"}` as the last frame before the
  close; other servers may, and a client must not rely on it. This is a guard, not a size
  anyone should send: the phone does send a pasted photo as one 0x0a (17 MB for a 4032 px PNG)
  and a big paste as one 0x10.
- **Core control requests: at most 64 KiB.** A client keeps every core-subset control
  request (0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x2e, 0x30, 0x34, 0x38) within 64 KiB
  (`64 << 10`, 65536 bytes). A length prefix over it on one of these, or on 0x35 (dch's own view
  frame), gets `0x13 {"message": "frame too large"}` and a close, on the header alone, from both
  servers: `dch serve` (RF_CTRL_MAX, v1.99.0 rframe.h:21, rframe.c:134-141 and :189-190,
  serve.c:1933-1938) and Prosper since #1136 (`maxControlFrame`). A length of exactly 64 KiB is
  read. A 0x36 on 8772 has the same limit, with the code `too_large` (#3254), and so has a 0x39 (#3516). 0x10 data on a connection that carries a page is at most
  64 KiB. Other 0x10 data and the other Mac-only frames are bounded only by the receive guard above (Prosper's
  `maxRequestFrame`).

## Connections

- **One operation per connection.** A request/reply verb gets its reply and the client closes.
  An attach, a create and a watch own their connection for its life.
- **Replies are matched by type, not by order.** Requests may be pipelined on one connection,
  but a client must not assume replies come back in the order it sent the requests:
  - A client must not pipeline two requests whose replies can share a type. 0x13 answers
    every error and 0x14 answers kill, rename, 0x0a, 0x17 and most `ops` verbs, so after
    one of those a client waits for its reply before it sends another request that gets a
    reply.
  - Frames that get no reply (0x10 input, 0x05 resize, 0x07 redraw) may follow any request
    at once: a server handles a connection's frames in the order they arrive. The phone
    sends 0x0a and then the ctrl-V 0x10 without waiting for the 0x14, and Prosper sets the
    pasteboard before it reads the next frame.
  - 0x08 → 0x18, 0x03 → 0x11 and 0x09 → 0x19 never answer 0x13, so they may be pipelined
    with each other. The exceptions: `dch serve` answers a 0x08 that states a newer major
    `proto` with 0x13 (see [Versioning](#versioning)), and a frame over a size guard may get
    0x13 then a close: the receive guard on any type, the 64 KiB core-request limit on both
    servers (see [Framing](#framing)).
  - Prosper answers 0x03, 0x04 and 0x06 at once, in the order they arrive; 0x09 too on a
    connection that has not attached.
  - These replies can trail replies to frames sent after them: 0x08 (Prosper waits up to
    0.25 s for a dch version probe), 0x09 on an attached connection (it reads dch's screen
    off the connection), and every `ops`-gated request but 0x02 and 0x0a (Mac-only frames run
    off the connection too, as does 0x30 ctl). 0x0a is gated yet answered at once, before the
    next frame is read; 0x02 gets no reply (its session's output follows).
  - The phone sends one request per connection.
- **One in flight.** These Mac-only requests allow one in flight per connection: 0x0b-0x0f,
  0x15, 0x16, 0x1e, 0x1f, 0x22-0x26, 0x28, 0x29, 0x2c, 0x2d, 0x2f. Another of them while one is in
  flight gets `0x13 {"message": "busy with an earlier request"}` at once, ahead of the first
  one's reply. 0x30 ctl allows one in flight per connection too, answered with `dch serve`'s coded
  busy instead (see [0x30 ctl](#0x30-ctl-gate-ctl)); a 0x30 while a Mac-only request is in flight
  gets `ctl needs its own connection`, and a Mac-only request on a ctl connection is dropped unread
  (a ctl connection takes only ctl frames). The others are never refused as busy:
  - the base frames, 0x02 create, 0x0a putClipboard and 0x17 putClipboardText are handled even
    while a request is in flight;
  - a second 0x2e on a connection that is already watching is ignored (no reply);
  - a 0x2e on a connection that attached, chatted, uploaded or has a request in flight gets
    `0x13 {"message": "watch needs its own connection"}`.
- **Unknown frame types are ignored**: no reply, the connection stays open. A client tells an
  old server by a missing reply (the phone gives 0x08 two seconds).
- Everything malformed is a 0x13 reply (0x01 and 0x02 included: `malformed attach request` /
  `malformed create request`, nothing starts, both servers, Prosper since #879), except 0x04 kill
  and 0x06 rename, which answer the empty 0x14; 0x05 resize and 0x07 redraw, which answer nothing;
  0x0a putClipboard, which answers 0x14 (see [M11](#known-gaps)); and a length over the receive
  guard, which closes. "Malformed" is `dch serve`'s reading (rq_json, v1.58.0 serve.c:145-163;
  Prosper since #885): not a JSON object, a NUL byte anywhere (so UTF-16 or UTF-32 JSON), or a
  UTF-8 BOM before the object (json.c:67-70 skips only space, tab, CR and LF); an empty payload
  reads as `{}`. Malformed too, on both servers: invalid UTF-8 anywhere (a stray continuation byte, a
  C0, C1 or F5-FF lead, an overlong form, an encoded surrogate, a scalar past U+10FFFF; utf8_ok,
  json.c:16-53, before any token), a number `json_number` refuses (`01`, `-`, `1.`, `.5`, `1e`;
  json.c:142-171), nesting deeper than 1024 (json.c:59, :262-263) and a trailing comma before `}` or
  `]` (json.c:185-189, :218-221; Prosper since #951). Prosper also refuses what serve reads in two
  cases: nesting deeper than 64 (#3606; 513 before) and a number past a double's range
  (`1e400`); both stay (#1136: no client sends either, and reading them needs a JSON reader of
  Prosper's own). A value given twice, or a string that decodes to a NUL or holds a lone surrogate
  escape (`\ud800` with no low half), is no readable value: that one key reads as of the wrong type
  (json.c:288-384, rframe.c:301-322), as each frame's section says.
- **When Prosper closes a connection.** A client must expect a close at any time. Only 0x12
  exit means the session's client ended (the session too, unless it carries `"why": "detach"`);
  every other close is a refusal, a dropped link or the
  client's own FIN. Prosper closes:
  - on a length prefix over the receive guard, or over 64 KiB on a core control request (0x13
    `frame too large` first; see [Framing](#framing));
  - after 0x12 exit (the FIN follows the frame);
  - after a refused 0x39 but `busy`, and a connection that carries a page for the reasons in [its chapter](#0x39-web-gate-web_blocks-web_carry) (#3516);
  - when an attach or create fails to spawn (0x13 first, see below);
  - after a refused 0x30 (0x13 first; not a busy one, nor `ctl needs its own connection`), after
    0x01, 0x02, 0x04-0x07, 0x09 or 0x2e on a ctl connection (0x13 `a ctl connection takes only ctl
    frames` first; other frames there are dropped unread), and when a
    warm ctl connection has been idle for 300 s (#841, see [0x30 ctl](#0x30-ctl-gate-ctl));
  - when another connection attaches to the same session (the newest wins; no frame);
  - when an attached session's output has not been taken by the socket for 20 s;
  - when a frame of a 0x16 reply (the 0x1a header or a 0x10 chunk) has not been taken by
    the socket for 60 s;
  - when a ctl's output (0x31 or 0x32) has not been taken by the socket for 20 s, or until 20 s
    past the ctl's timeout when that is later (`--follow` and `--xray --follow` have none: 20 s).
    No frame; a running ctl is ended as on a close. `dch serve` 1.59.0+ the same (#201, `STALL_MS`,
    serve.c:2262-2270@v1.73.0), counted from the socket's last progress on any unsent output; Prosper
    counts from the hand-off of each 0x31 or 0x32 (#1013);
  - on a watch stream: when a fifth stream of the same device opens (the device's oldest
    stream is closed), when 32 frames are unsent, or when the server loses its list;
  - during a 0x23 clipboardUpload, when the Mac's user cancels the incoming item;
  - when the server stops (Remote Terminal turned off; a failed listener alone closes no
    connection);
  - at once, for a peer outside 100.64.0.0/10 (no frame is read or sent);
  - once the owner check refuses the peer (#777; at most 2 s after accept, no frame is read
    or sent);
  - at once, for a connection that reaches a listener Prosper has just replaced (a race
    while it rebinds; no frame is read or sent);
  - **at once, when the client closes its sending side** (its FIN, a half-close with
    `shutdown(SHUT_WR)` included). Replies still pending then are dropped: 0x08's (it can
    wait up to 0.25 s), 0x09's on an attached connection, any `ops`-gated one. A reply
    Prosper sent just before the FIN can be lost too. **A client must not half-close before
    it has read every reply it waits for.**

## Replies every frame shares

| Type | Name | Payload |
|------|------|---------|
| 0x13 | error | `{"message": string}`: one line, shown to the user as written. |
| 0x14 | ok | Empty for kill, rename, putClipboard; a JSON object where the frame says so. A client accepts both. |

## `ops`: what a client may send

0x08's reply carries `ops`, an array of strings. The **base frames** (0x01, 0x03-0x09, 0x10)
are not in `ops`: a server that answers 0x08 serves them. Every other request is sent **only
when its op is listed**, so a server answers exactly what it advertises and need not answer the
rest.

Two base-range frames are capabilities too: `create` (0x02) and `paste_image` (0x0a). A server
lists each when it serves it. Older Prosper served them without listing them, so a client gates
them like this:
- **new session (0x02)**: allowed when `server` is `"prosper"` or absent, or `create` is in
  `ops`. Every Prosper that answers 0x08 serves 0x02 (both first shipped in v2.123.0).
- **image paste (0x0a)**: allowed when `server` is `"prosper"` or absent, or `paste_image` is in
  `ops`. "Absent" is not exact here: no released Prosper sends `server` before v2.174.0, and
  0x0a first shipped in v2.134.0, so a Prosper from v2.123.0 to v2.133.x passes this gate yet
  ignores 0x0a (an unknown frame type). Nothing hangs: the phone sends 0x0a without waiting
  for its 0x14 and then the ctrl-V, so on such a Mac the image is dropped and the ctrl-V pastes
  whatever the Mac's clipboard already held.

Prosper lists both, always (#800). `dch serve` lists `create` only with `--allow-create`, and
`paste_image` only once it supports 0x0a; the two are independent. On Prosper, neither "Run
commands from iPhone" nor clipboard sync limits 0x02 or 0x0a: those settings gate only the
`commands` and `clipboard` frames.

Prosper's ops and their frames:

| op | Frames it gates | Prosper lists it |
|----|-----------------|------------------|
| `history` | 0x0b | always |
| `revive` | 0x0c | always |
| `revive_no_message` | 0x0c's `"no_message": true` | while the control dch is 1.27.0+ |
| `restart` | 0x0d | always |
| `stop` | 0x0e | always |
| `library` | 0x0f | always |
| `pin` | 0x24 | always |
| `forget` | 0x25, 0x26 | always |
| `snippets_put` | 0x2c | always |
| `sidekick` | 0x2d (and the 0x2e stream's sidekick frame) | always |
| `groups` | 0x2f (and the 0x2e stream's groups key) | always (#1756) |
| `clipboard` | 0x15, 0x16, 0x17, 0x22, 0x23 | while clipboard sync is on |
| `clipboard_max_side` | 0x16's `max_side` | only beside `clipboard` |
| `chat` | 0x1e, 0x1f | while the agent model is on disk |
| `commands` | 0x28, 0x29 | while "Run commands from iPhone" is on |
| `watch` | 0x2e | while Agent Island lists Remote Terminal's socket dir |
| `create` | 0x02 | always (dch serve: only with `--allow-create`) |
| `paste_image` | 0x0a | always (dch serve: only once it supports 0x0a) |
| `ctl` | 0x30 (replies 0x31, 0x32, 0x33) | always, since #838 (dch serve: 1.41.0+) |
| `ctl-cancel` | 0x34 | always, since #838 (dch serve: the release after 1.41.0) |
| `xray` | 0x30 with `--xray` | dch serve 1.55.0+; Prosper while the dch its ctl runs is 1.91.0 or later (#1357, see [the xray gate](#0x30-ctl-gate-ctl)) |
| `ctl-manage` | 0x30 with `--restart`, `--group-set`, `--stop-shell`, `--view-agent` | dch serve 1.307.0+; Prosper with dch 1.307.0 or later (#3319) |
| `ctl-files` | 0x30 with `--read-file` | dch serve 1.309.0+; Prosper with dch 1.309.0 or later (#3319) |
| `ctl-tail` | 0x30 with `--tail` | dch serve 1.310.0+; Prosper with dch 1.310.0 or later (#3319) |
| `ctl-stdin` | 0x30 with `--spawn … --say-stdin --json`, and 0x38 | dch serve 1.308.0+; Prosper with dch 1.308.0 or later (#3320) |
| `ctl-say-stdin` | 0x30 with `--say <name> --say-stdin --json`, and 0x38 | dch serve 1.320.0+; Prosper with dch 1.320.0 or later (#3669) |
| `ctl-revive-model` | 0x30 with `--revive <name> --json` and `--model`, `--effort` | dch serve 1.320.0+; Prosper with dch 1.320.0 or later and only with `create` (#3669) |
| `ctl-put` | 0x30 with `--put-file`, and 0x38 | dch serve 1.310.0+; Prosper with dch 1.310.0 or later (#3320) |
| `ctl-tell` | 0x30 with `--tell`, and 0x38 | dch serve 1.315.0+; Prosper with dch 1.315.0 or later (#3334) |
| `ctl-interrupt` | 0x30 with `--interrupt` | dch serve 1.316.0+; Prosper with dch 1.316.0 or later (#3334) |
| `xray-recent` | 0x30 with `--xray … --recent` | dch serve 1.316.0+; Prosper with `xray` and dch 1.316.0 or later, never with a dch shim (#3334) |
| `ctl-groups` | 0x30 with `--group-rename`, `--group-edit` | dch serve: never; Prosper beside `ctl` and only with `create`, whatever its dch (#3311) |
| `signin_passkey` | 0x36 | dch serve: never; Prosper on 8772 only, in a build with the frame and while the Mac has its key (#3254) |
| `web_blocks` | 0x39 with `list` and `open` | dch serve: never; Prosper for a device the owner check named (#3516) |
| `web_carry` | 0x39 with `carry`, and 0x3a | as `web_blocks` (#3516) |
| `web_look` | 0x39 with `look` and `act`, and 0x3b | dch serve: never; Prosper on 8772 only, for the iPhone the person let in and while pictures are on (#3519) |

## Core subset and Mac-only frames

A **dch server** serves the core subset; everything else is Mac-only and absent from its `ops`.

| Type | Name | Direction | Core | Gate |
|------|------|-----------|------|------|
| 0x08 | machineInfo | C→S | yes | base |
| 0x18 | machineInfoResp | S→C | yes | |
| 0x03 | list | C→S | yes | base |
| 0x11 | listResp | S→C | yes | |
| 0x2e | watch | C→S | yes | `watch` |
| 0x01 | attach | C→S | yes | base |
| 0x02 | create | C→S | yes | `create` (or `server` `"prosper"`/absent) |
| 0x10 | data | both | yes | base |
| 0x05 | resize | C→S | yes | base |
| 0x07 | redraw | C→S | yes | base |
| 0x09 | snapshot | C→S | yes | base |
| 0x19 | snapshotResp | S→C | yes | |
| 0x12 | exit | S→C | yes | |
| 0x04 | kill | C→S | yes | base |
| 0x06 | rename | C→S | yes | base |
| 0x13 | error | S→C | yes | |
| 0x14 | ok | S→C | yes | |
| 0x30 | ctl | C→S | yes (1.1) | `ctl` |
| 0x31 | ctlStdout | S→C | yes (1.1) | |
| 0x32 | ctlStderr | S→C | yes (1.1) | |
| 0x33 | ctlExit | S→C | yes (1.1) | |
| 0x34 | ctlCancel | C→S | yes (1.1) | `ctl-cancel` |
| 0x38 | ctlStdin | C→S | yes (1.1) | `ctl-stdin`, `ctl-put` or `ctl-tell` |
| 0x0a | putClipboard | C→S | no (Mac) | `paste_image` (or `server` `"prosper"`/absent) |
| 0x0b-0x0f, 0x15-0x17, 0x1a-0x1f, 0x20-0x2d, 0x2f, 0x36 (0x37 kept free), 0x39 to 0x3b | see below | | no (Mac) | per `ops` |

## Core frames

### 0x08 machineInfo → 0x18 machineInfoResp

Request: empty, `{}` or `{"proto": string}` (see [Versioning](#versioning)). Prosper ignores the
payload. Reply: one 0x18; `dch serve` answers 0x13 instead when `proto` states a newer major than
its own. Prosper never answers 0x08 with an error.

| Key | Type | Required | Meaning |
|-----|------|----------|---------|
| `device_id` | string | **yes** | Stable id of the host. Without it the phone's `decodeMachineInfo` returns nil and treats the host as a legacy Mac with no ops. Prosper: lowercase hex SHA-256 of the host UUID. dch: hash of `/etc/machine-id`, or a UUID kept in its state dir. **Never derived from an IP.** |
| `hostname` | string | yes | The host's name for display. Prosper sends the computer name (`Host.current().localizedName`); dch sends `gethostname()`. |
| `ops` | [string] | yes | See [`ops`](#ops-what-a-client-may-send), `create` and `paste_image` included. Unknown names are ignored. |
| `server` | string | yes (1.0) | `"prosper"` or `"dch"`. |
| `os` | string | yes (1.0) | Human-readable OS and version: `"macOS 27.0"`, `"Linux 6.8"`. |
| `name` | string | yes (1.0) | Display name. Prosper: the computer name (equal to `hostname`). |
| `proto` | string | yes (1.0) | `"1.1"` (`"1.0"` before #838). See [Versioning](#versioning). |
| `wakeId` | string | no | Prosper's remote-wake id, only while remote wake is set up. **A dch server leaves it absent.** |
| `tls` | string | no | Prosper: the hash of the Mac's key, 43 characters, only while [port 8772](#port-8772-the-same-frames-inside-tls) is ready. **A dch server leaves it absent.** |

Example (Prosper, clipboard sync off, no model, commands off, no watch):

```json
{"device_id": "3f9a…", "hostname": "Studio", "name": "Studio", "server": "prosper",
 "os": "macOS 27.0", "proto": "1.1",
 "ops": ["history", "revive", "restart", "stop", "library", "pin", "forget", "snippets_put",
         "sidekick", "groups", "create", "paste_image", "ctl"]}
```

A `dch serve` without `--allow-create` does not list `create`; it lists `paste_image` only once
it supports 0x0a, whatever `--allow-create` says.

### 0x03 list → 0x11 listResp

Request: empty. Reply: one 0x11, a JSON array of rows. **The row order is unspecified;
clients sort.** Prosper sends rows sorted by name when it answers from Agent Island's list, but
in `dch --ls-json` order, which is unsorted, when it forks dch instead: with no island list for
Remote Terminal's directory, and after a kill, rename, create, attach, revive, restart or stop
until the island publishes again at least 5 s later. Each row's keys are sorted.

| Key | Type | Required | Meaning |
|-----|------|----------|---------|
| `name` | string | yes | The dch session name: what attach, kill and rename take. |
| `alias` | string | no | Display alias (dch's alias, else the Claude Code session name); absent when empty. |
| `state` | string | no | `working`, `idle`, `blocked` or `done`; absent when unknown. Prosper's answer from the island list reports a blocked session it is answering automatically as `working`. |
| `agents` | int | no | Live subagents; absent when 0. |
| `cwd` | string | no | Since the 2026-11-12 amendment (dch 1.52.0, Prosper #877): the session's start directory as `getcwd` gave its master (absolute, no trailing slash, `/` the one exception), from the session's live history record, passed on as dch read it. **Absent, never `null` or `""`**, when there is no record (`DCH_NO_HISTORY`, an older dch), the record has no cwd, or the path is 512 bytes of UTF-8 or longer (dch serve's `cwd[512]`, serve.c:340@v1.54.0). An older client ignores it. |
| `meta` | object | no | `{"prs": {"open": [{url, repo, title, num?}], "merged"?: int}}`; only allowlisted `https://github.com/<owner>/<repo>/pull/<n>` URLs. |
| `meta_epoch` | int | no | When `meta` last changed (epoch seconds); absent when unknown. |
| `model` | string | no | Prosper #1519: the session's model as the Mac row's badge names it (e.g. `Opus 4.7`), only when it differs from the Mac's Default model; absent when equal, unknown or over 128 bytes. An older client ignores it. |
| `effort` | string | no | Prosper #1519: `low`, `medium`, `high`, `xhigh` or `max`, only when it differs from the Mac's Default effort; absent otherwise. |
| `activity` | int | no | Prosper #1519: the session's last activity (epoch seconds, the Mac row's age is computed from it); absent when unknown (0). |
| `group` | string or null | no | Since #3176: the name of the session's group as dch gave it, never folded (a client compares names exactly). `null`: in no group (Prosper also for a Text Viewer editor session). Absent: unknown (dch older than 1.196.0), so a client places the row by the groups' patterns itself. |
| `group_manual` | string or null | no | Since #3176: the group the session was moved to by hand. `null`: Automatic (Prosper also for an editor session). Absent: unknown, read as Automatic. |
| `block` | object | no | Since #3188: `{"type": string, "title": string, "beside": string}` for a session a program started as a block (`--block`): its kind, its title and the name of the session it belongs beside. `type` is never empty; `title` and `beside` may be `""`. Absent: an ordinary session, a Text Viewer editor session, or unknown. |
| `claude_foreground` | bool | no | Since #3342: `false` while the session's Claude Code is suspended or in the background (a shell reads what is typed), `true` while it is in front. Absent: unknown (no Claude, an older dch) or a Text Viewer editor session. |
| `state_reason` | string | no | Since #3342: why the session is in its `state`: the question or prompt of a blocked one, a failed turn's error, `compacting`. Text from the program: show it as plain text only. One line with no control or direction characters, at most 200 characters. Absent when there is none, for a Text Viewer editor session, for a session Prosper is answering automatically, and when the frame would pass 1 MiB (the longest reasons go first, before any `harness`). |

A payload that is not a JSON array is an error on the phone (it keeps its rows). No error reply.

### 0x2e watch (gate: `watch`)

The live list, pushed (#765). On a connection of its own.

Request: empty, `{}` or `{"device_id": string}`. `device_id` is optional: without it the server
keys the stream by the peer's address for the per-device stream cap, as Prosper does. The phone
sends it (Q8).

Errors, each a 0x13 and the stream does not open:
- the payload is not a JSON object: `malformed watch request: send {}`;
- the connection already attached, chatted, uploaded or has a request in flight:
  `watch needs its own connection`;
- the server has no list to stream (Prosper: Agent Island does not list Remote Terminal's dir;
  the client falls back to polling 0x03).
- the server already has 32 live streams across all its connections (#987; `dch serve` has no global
  cap, only 16 per peer, serve.c:2680@v1.73.0): `0x13 {"code": "busy", "message": "this Mac has 32 session
  list streams open already"}` as `dch serve`'s per-peer refusal (WATCH_BUSY_JSON, serve.c:77), then the
  connection closes; the client falls back to polling 0x03. A device at its own 4-stream cap is not refused
  at the ceiling: its oldest is closed and the new one takes that slot.

A second 0x2e on a connection that is already a stream is ignored: no reply, the stream goes on.

Stream, all server to client, until either side closes:
1. **Snapshot first**: one 0x11 listResp with the whole list.
2. If `sidekick` is in ops: `0x14 {"sidekick": {"pattern": string, "updated": int}, "groups": {"groups": [{id, name, pattern}], "updated": int}}`
   (the `groups` value is what 0x2f answers, #1756; `sidekick` mirrors group 0's pattern, "" with none), then again
   whenever the pattern or the groups change, at most one per second (the trailing value always sent).
3. **Changes**: a 0x11 whenever the payload differs from the last one sent, **coalesced** to at
   most one per second; the trailing change is always sent. A change back to what the client
   has sends nothing.
4. **Heartbeat**: `0x14 {}` after 25 s with nothing else sent. A client calls 60 s of silence dead.
5. At most 4 streams per device: a fifth closes that device's oldest. At most 32 streams in all (above). A client that stops
   reading (32 frames unsent) is closed rather than buffered. A server that loses its list
   closes every stream; the client reconnects, is refused and polls.

A watch stream does not count as an attached client for Prosper's keep-awake.

### 0x01 attach, 0x02 create, and the attached connection

Requests:
- 0x01 attach: `{"name": string, "cols": int, "rows": int}`. On Prosper, and on `dch serve`
  with `--allow-create`, it is attach-or-create (dch's `-n`): an attach to a name with no live
  session, a session whose master is gone included, starts it. `dch serve` without
  `--allow-create` answers an attach to a name not in its list with 0x13
  `{"message": "no session named <name> …"}` and starts nothing. A client that wants a new
  session sends 0x02 where `create` is listed.
- 0x02 create: `{"name"?: string, "command": [string], "cols": int, "rows": int}`. No name: dch
  picks one. `command` empty: the default shell. The command is never read as flags: Prosper
  spawns `dch -E [-n <name>] -- <command...>` (#803), so `["-kl"]` runs a program named `-kl`.
  A nameless create gets its name from dch, and 1.0 does not announce it: the client learns it
  from its next 0x11 list or from the watch stream (a later minor may add a key that carries it).
- `cols`/`rows` set the session's initial window size; 80×24 when missing.

The connection then carries one session:
- **Redraw on attach.** The server's first 0x10 bytes are a full repaint of the session's
  screen. Prosper gets this by spawning a real `dch -E -f -n <name>` client in a pty, so the
  master repaints for the new client. `dch serve` must send the same repaint on attach.
- 0x10 data, client to server: raw bytes for the session's input (keys, pastes).
- 0x10 data, server to client: raw pty output.
- 0x05 resize `{"cols": int, "rows": int}`: the session's window size (80×24 for a missing key,
  one that is not a positive JSON integer (`30.0`, `1e2`, `true` and `"30"` are not: tok_int, v1.58.0
  rframe.c:282-298), or one given twice; above 1000 it is 1000: rq_size, v1.58.0 serve.c:168-179, the
  same for 0x01 and 0x02; Prosper since #885, the integer rule since #886). No reply.
- 0x07 redraw (empty): force a repaint, and re-arm the session's terminal modes. The server
  shrinks the pty a row and restores it 120 ms later (not while a shrink is pending), then sends
  SIGURG to its own dch client while that is still running, shrink or not. A dch 1.58.0+ client
  answers it by attaching again, so its master re-sends the session's DEC modes (mouse, focus,
  bracketed paste, the alternate screen) and kitty keyboard flags, then repaints; an older client
  ignores SIGURG (its default). So a phone whose terminal lost those modes gets them back without
  attaching again (`dch serve` 1.58.0 serve.c:1815-1829, attach.c:213-224 and :1134-1149,
  master.c:3863-3930; Prosper since #885, which only shrank the pty before). No reply.
- 0x05 and 0x07 on a connection that has not attached are ignored: no reply, no error (Prosper:
  there is no pty to size or repaint).
- 0x09 snapshot (empty) → 0x19 snapshotResp: raw ANSI of the session's current screen from
  dch's VT mirror (the output of `dch --read --ansi`), with the caret appended as
  `ESC[row;colH` when known. Prosper and `dch serve` (Q4) answer it the same way. **Empty**
  when the server has no screen to offer, for example: no mirror (a lite build, a master that
  predates dch 1.2), a connection that has not attached, an attached create with no session
  name (Prosper), or a `dch --read` that fails or prints nothing (Prosper). The client keeps
  what it has. 0x09 never answers 0x13
  (a frame-too-large 0x13 aside, see [Framing](#framing)): a server with no screen to offer
  sends an empty 0x19.
- 0x12 exit `{"code": int, "why"?: "detach"}`: the session's client exited; the server then closes (the FIN
  follows the frame). `code` is the exit status of the dch client the server ran, not of the
  session's program: a create of `exit 3` can report 0. No golden fixture asserts a code (the
  format cannot express it). `"why": "detach"` (dch #217; Prosper since #1119), after `code`, when
  the client exited 0 (a signal is never 0), the attach or create named its session, and that session is
  still there: the session lives on (a `dch -d <name>` on the host, or `dch -d host:name`). "Still
  there" is dch 1.61.0's: a connect to `<sockdir>/<name>.sock` succeeds and the master then sends
  nothing for 100 ms (sock_live, serve.c:1962-1981 at v1.99.0, dch #230/#271; a SIGKILLed master's
  socket file refuses the connect, a dying master's resets it). dch 1.60.0 decided by a stat of the
  file, so it called a killed master a detach. The probe holds the exit frame up to 100 ms. Prosper
  does not count dch's macOS stuck master (a refused connect to a full backlog) as there. Absent in
  every other case: the session ended, the client exited non-zero or by a signal, a nameless create. A
  refused attach (0x13) sends no 0x12 at all. A client tells a detach by the key, never by its
  absence: a server older than dch 1.60.0 or Prosper #1119 never sends it. An older client ignores it.
- The client detaches by closing the TCP connection. The session lives on.
- One client per session: the newest attach to a session retires the server's older
  connections attached to it (Prosper).
- A second attach or create on the same connection is ignored. Attach or create on a
  watch, chat or clipboardUpload connection: 0x13 `"<kind> connections cannot attach or create"`.
- A name shaped like a Claude session_id (`m` + 16 hex digits, any case, after trimming ASCII
  space and `\t`-`\r`) that is not in the 0x03 list: 0x13 `name looks like a session_id`, nothing
  starts, the connection stays open (both servers, dch 1.46.1; Prosper #850). A listed session of
  that name (an older one) still attaches by its exact listed name. 0x06 refuses such an `alias` the
  same way and runs no `dch -m`. The checks before it come first (dch 1.46.1 serve.c:991-996 and
  :1154-1158, Prosper #863): such a name padded with a control (`\t`-`\r`), which `name_ok` refuses,
  gets 0x13 `invalid session name`, listed or not (Prosper since #877) (padded with spaces it gets the session_id text), and a 0x06
  whose `name` starts with `-` and whose alias is id-shaped gets the `-` message below.
- The name checks, in `dch serve`'s order (serve.c:990-1011@v1.54.0; Prosper since #877, which ran
  dch for most of these before). Each answers a 0x13, starts nothing, and leaves the connection open:
  0. A payload that is not a JSON object, holds a NUL byte or starts with a UTF-8 BOM (an empty one
     reads as `{}`): `malformed attach request` / `malformed create request` (v1.58.0 serve.c:145-163,
     :999-1003; Prosper since #879, the BOM since #885). A NUL byte refuses even a valid object:
     UTF-16 or UTF-32 JSON is malformed.
  1. `name` that is not a string, is given twice, is 257 bytes of UTF-8 or more (serve's 256-byte
     buffer), decodes to a NUL (a `\u0000` escape, json.c:48-53) or holds a lone surrogate escape
     (json.c:288-357; Prosper since #879, the duplicate and the surrogate since #885), attach and
     create alike, or an attach with no `name` or `""`: `attach needs a session name`.
  2. A first byte `-`, listed or not: `a session name starting with - can't be passed to dch`. A
     byte, so `-` followed by a combining mark counts.
  3. Not `name_ok` (a `/`, a control: C0, DEL, C1, the bidi embeddings, overrides and isolates
     U+202A-U+202E and U+2066-U+2069, the bidi marks U+200E, U+200F, U+061C and the separators
     U+2028, U+2029; more than 255 bytes): `invalid session name` (`name_ok` and `cp_ctl`, v1.57.0
     rframe.c:437-450 and :70-81; the marks and separators since dch 1.55.0, Prosper #879).
  4. The session_id shape above, which reads the list only now.
  A create with no `name` (or `""`) skips 2-4: dch picks the name. Then, for a 0x02 only, a
  `command` that is present but not an array of strings, given twice, holds a word that decodes to
  a NUL or a lone surrogate, or has more than 256 words: `malformed create request: command must be
  an array of strings` (v1.58.0 serve.c:1043-1056, MAX_CMD :101; Prosper since #885, which ran the
  default shell for one, or passed the NUL to `execve`). `dch serve` reads no `command` on a 0x01;
  Prosper runs one an attach brings when the attach starts the session (below), and reads one it
  cannot read as none.
- Prosper names an interactive Claude after its session (#877, as the Mac's New session does): a
  0x02 (or an attach that starts one) with a `name` and a `command` that runs Claude interactively
  gets `--name <name>` right after the `claude` word, any `-n`/`--name` of its own replaced. A
  shell, another program and `claude -p` run as sent; so does any command of a create with no
  name (dch picks the name, unknown to Prosper beforehand). `dch serve` runs the command as sent.
  A command that runs Claude interactively (0x02, or a 0x01 that starts the session) also gets
  `--model <m>` after its `--name` when the Mac's Agent Island Default model is set and the command
  names no `--model` of its own (#1228).
- A failed spawn (Prosper: `forkpty` fails, the Mac is out of ptys or processes): 0x13
  `{"message": "Could not start the session: ..."}`, then close; the 0x13 is sent as the last
  frame before the FIN. Frames the client sent after the attach on that connection are
  discarded.
- A 0x13 in answer to the attach or create (or any 0x13 followed by the server's FIN) is
  terminal for that connection: the client shows the message and does not reconnect to the
  same name on its own (a user action may retry). It is not a dropped link; an automatic
  reconnect would usually get the same 0x13. A 0x13 answering a later control frame on a live
  session (a refused kill, "busy with an earlier request", a kind that needs its own
  connection) is not terminal: the session stays attached.
- 0x10 on a connection with no session (and no upload) is dropped.

### 0x04 kill, 0x06 rename

- On a watch connection (after 0x2e) both get 0x13 `watch connections cannot kill or rename`,
  before the name is read: nothing runs and the stream stays open (both servers: `dch serve`
  since 1.66.0, serve.c:1175-1179; Prosper since #1178).
- 0x04 kill `{"name": string}` → 0x14 (empty). Ends the session (`dch -k`). A name starting
  with `-` → 0x13 `a session name starting with - can't be passed to dch` (both servers; a first
  byte, so `-` followed by a combining mark counts: Prosper since #879). A malformed
  payload or an unknown name still answers 0x14: dch's result is not reported. Any other name
  `name_ok` refuses (below) runs no `dch -k` and still answers 0x14 (both servers; v1.57.0
  serve.c:1174-1184, Prosper #879). So does a `name` given twice, or one that decodes to a NUL or
  holds a lone surrogate escape (both servers: jstr -1, v1.58.0 serve.c:1172, :1187; Prosper since #885).
- 0x06 rename `{"name": string, "alias": string}` → 0x14 (empty). `alias` `""` (or missing)
  clears it. Always 0x14 on `dch serve`, as kill. A name starting with `-`: `dch serve` answers 0x13 as for
  kill; Prosper answers 0x14, since it runs `dch -m <name> <alias>` and `-m` takes the next two
  arguments verbatim, so such a name is harmless there; with an id-shaped `alias`, which both
  servers refuse, Prosper answers `dch serve`'s `-` message (#863). Prosper (#811) answers 0x13 when
  `dch -m` exits non-zero or cannot run: `Couldn't rename <name>: no session: <name>` for dch's own
  no-session line (a remote `host:name` too), a sentence for an id-shaped new name, else
  `Couldn't rename <name>: dch exited <N>`; dch's own stderr line is never sent (#988). A malformed
  payload still answers 0x14. A `name`
  `name_ok` refuses that does not start with `-` (a `/`, a control, the code points listed under
  0x01, more than 255 bytes) runs no `dch -m` on either server: `dch serve` answers the empty 0x14
  (v1.57.0 serve.c:1174-1184), Prosper 0x13 `invalid session name` (#879, as it reports any rename it
  did not do). The id-shaped `alias` check comes first on both. An `alias` that is present but no
  readable string (not a string, given twice, a NUL or a lone surrogate once decoded, 1024 bytes or
  more: serve's `alias[1024]`) runs no `dch -m` and answers the empty 0x14 on both servers (v1.58.0
  serve.c:1167, :1174, :1187; Prosper since #885, which cleared the alias for one before).
- `dch serve` keeps this in 1.0 (Q2): failure is not reported, and 0x13 is only for a name
  starting with `-`. Prosper's kill does not report failure either; a client handles a 0x13 to either frame.

### 0x30 ctl (gate: `ctl`)

Since 1.1 (#838; dch serve 1.41.0, dch #114). Runs one of dch's control verbs on the host, as
the host's own dch, and streams its output back: what a dch client sends for
`dch <verb> host:name …`.

Request: `0x30 {"argv": [string, ...], "cwd"?: string, "stdin"?: int}`.
- `argv` is dch's argv minus the program, with the host-local session name (never `host:name`).
  The server runs its own dch with exactly that argv, never through a shell (Prosper: the dch its
  attach runs, the bundled one first), in the same socket dir as list, kill and rename.
- `cwd`, for `--spawn` only: the directory the new session starts in. An absolute path to an
  existing directory on the host. Without it the child runs in the host user's home directory.
- `stdin`: how many bytes follow for the verb, a whole number (see [a ctl with input](#a-ctl-with-input-0x38)).
- Other keys are ignored (a minor version may add some).

Cancel: `0x34` (empty payload, client to server; `ctl-cancel` in `ops`). As `dch serve` 1.42.0
(amendment 2026-11-10): the server forwards nothing more of the running ctl's output, sends its dch
SIGTERM and, if that dch has not exited by the end of the verb's grace (below), SIGKILL (Prosper: to
its whole process group); once dch exits the request ends with `0x33 {"exit": 2, "why": "cancel"}` whatever dch's own exit
was. A 0x34 with no ctl running, a second one, or one after the 0x33 went out, is ignored: no
frame. After the cut nothing is typed or sent into the session, except a late Enter, which dch
reports as `withdrawn` (see [the grace](#the-sigkill-grace)). Prosper, like `dch serve`, reads
dch's pipes until the reap and drops what it reads. (1.1 before the amendment: dch's own exit, and
the output it wrote on its way out.)

Replies, all server to client:

| Type | Name | Payload |
|------|------|---------|
| 0x31 | ctlStdout | raw bytes: the next chunk of dch's stdout |
| 0x32 | ctlStderr | raw bytes: the next chunk of dch's stderr |
| 0x33 | ctlExit | `{"exit": int, "why"?: "cap" \| "timeout" \| "cancel" \| "input"}`: always the last frame of a ctl that ran |
| 0x13 | error | `{"message": string}`: refused, nothing ran (or dch could not be started), then the FIN; or `{"code": "busy", "message": string}`, the connection stays open |

A ctl gets exactly one of: one 0x13 (then the FIN), or any number of 0x31/0x32 chunks then exactly one 0x33. `exit` is
dch's own exit status (Prosper: 128 + the signal for a dch killed by a signal); `why` is present
only when the server ended it (below). The two streams come from two pipes, so a 0x31 and a 0x32
may arrive in another order than dch wrote them; each stream's own bytes stay in order.

**The allowlist.** Per verb and per flag; anything not in this table is refused with 0x13 and
nothing runs. `<name>` is a session name; `--json`, `--ansi`, `--cursor`, `--no-message` may
appear in any order after the name.

| Verb (`argv[0]`) | Rest of `argv` | Notes |
|------------------|----------------|-------|
| `--read` | `<name> [--ansi] [--cursor] [--recent [N]]` | a word after `--recent` that starts with a digit is `N`: 1-5 digits, 1-65535 |
| `--send`, `--run` | `<name> [--] <text...>` | |
| `--keys` | `<name> [--] <key...>` | |
| `--follow` | `<name>` | streams; no cap, no timeout |
| `--status` | `<name>` | |
| `-k`, `-d` | `<name>` | |
| `-m` | `<name> <alias>` | the alias is required (it may be `""`) and taken verbatim |
| `--spawn` | `<name> [--] [cmd...]`, and `"cwd"` | create gate |
| `--spawn` | `<name> --say-stdin --json [--] [cmd...]`, `"cwd"` and `"stdin"` | `ctl-stdin`; create gate; 660 s; the new agent's first prompt as input |
| `--put-file` | `<file name> --json`, and `"stdin"` | `ctl-put`; no session, no host, not behind the create gate; 660 s; the file as input |
| `--revive` | `<name> [--as <new>] [--no-message] --json` | create gate; never `--all` |
| `--revive` | `<name> --json` and then `--model <m>`, `--effort <e>` or both | `ctl-revive-model`; create gate; each value one word of 1 to 128 printable ASCII characters, no leading `-`. Prosper takes exactly this order and nothing beside it; `dch serve` takes any order, `--as` and `--no-message` too |
| `--history` | `--json` | no name |
| `--ls-json` | nothing | the phone's Agents and Shells tabs; no name, no flag. `dch serve` has it from 1.227.0 (#778); the Mac allows it for older serve too (#2176). Refusals: `unexpected <word> after --ls-json`, `<flag> is not allowed with --ls-json` |
| `--pin`, `--unpin` | `<name>... --json` | |
| `--forget` | `<name>... --json` or `--all --json` | never both, never `-f` |
| `--stop` | `<name>... --json` | no `--all` |
| `--say` | `<name> --json -- <text...>` | the `--` is required |
| `--say` | `<name> --say-stdin --json`, and `"stdin"` | `ctl-say-stdin`; 660 s; the message as input. Prosper takes exactly this order; `dch serve` takes the two flags in either one |
| `--xray` | `<name> --json` | only with `xray` in `ops` (below) |
| `--xray` | `<name> --ref <text> [--scope session\|project\|all] [--full] [--budget-ms <n>] --json` | NDJSON on 0x31; 60 s (dch's own 10 s cap normally ends it first) |
| `--xray` | `<name> --follow --json` | streams; no cap, no timeout |
| `--xray` | `<name> --chapter <anchor> --json` | `<anchor>` as `--xray --json` gives it |
| `--xray` | `<name> --clear --json` | empties the session's xray ring; `<name>` may be its session_id (#1562) |
| `--xray` | `<name> --search <text> --json`, `<name> --tasks --json`, `<name> --memory --json` | `--follow` may take `--tasks` and `--memory` |
| `--restart` | `<name> --include-agents --json` | `ctl-manage`; create gate; 660 s; never killed once it runs (below) |
| `--group-set` | `<name> <group> --json` or `<name> --auto --json` | `ctl-manage` |
| `--stop-shell` | `<name> <id> --json` | `ctl-manage` |
| `--view-agent` | `<name> <id\|main> --json` | `ctl-manage`; 660 s |
| `--read-file` | `<name> <path> --json` | `ctl-files` |
| `--tail` | `<name> --shell <id> --json` or `<name> --agent <id> --json` | `ctl-tail` |
| `--tell` | `<name> --id <id> --kind <kind> - --json`, and `"stdin"` | `ctl-tell`; not behind the create gate; 60 s; the text as input (below) |
| `--interrupt` | `<name> --json` | `ctl-interrupt`; not behind the create gate; 60 s; one JSON line, `exit` 0 sent or 3 not sent with a `why` |
| `--xray` | `<name> [--follow] --recent --json` | `xray-recent`; with `--follow` its `--tasks`, `--memory` and `--schedules` too, nothing else |
| `--group-rename` | `<old> <new> --json` | `ctl-groups`; create gate; a group, no session; exactly this order; 60 s |
| `--group-edit` | `<group> --add --json`, `<group> --delete --json`, `<group> --pattern <regex> --json`, `<group> --color <#rrggbb\|none> --json` | the same |

The rules behind it:
- `argv` has 2 to 1024 elements (dch's `CTL_ARGV_MAX`), every one a string; `["--ls-json"]` alone is the one argv of 1 element (dch serve from 1.227.0, #778; the Mac allows it for older serve too, #2176).
- Every name (each `<name>`, and `--as`'s `<new>`) passes dch serve's `name_ok`: non-empty, at
  most 255 bytes, no leading `-`, no `/`, no control character (C0, DEL, C1, U+202A-U+202E,
  U+2066-U+2069, and since dch 1.55.0 U+200E, U+200F, U+061C, U+2028, U+2029: v1.57.0 rframe.c:70-81),
  and not `serve` (dch's `ctl_name`, v1.57.0 rframe.c:560-569). Prosper since #879 for the five.
- **No `:` in a name** (each `<name>`, and `--as`'s `<new>`): dch reads a name with `:` as
  `host:name` and dials that host with the serving host's identity, a relay. Free text (the words
  of `--send`, `--run`, `--keys`, `--say`, `--spawn`'s command, `--ref`'s text) and `-m`'s alias
  may contain `:`.
- `--json` is required wherever the table lists it (dch's `CTL_JSON`).
- A flag is a word that starts with `-` and is longer than `-` (dch's own test). dch keeps
  reading flags after a verb's name until `--` or the first word that is not a flag, so every
  flag in that run is checked: `--send x -k y` would kill `y`, and is refused. After `--`, or the
  first plain word, of `--send`, `--run`, `--keys`, `--spawn` and `--say`, every word is text or
  the command and is never read as a flag.
- Never `--config`, `serve`, `-h`/`--help`, `-f`, `--size`, `--env`, `--all` (but `--forget
  --all`), or any verb or flag not listed.
- `--xray`'s flags may come in any order, each once: `--json` always, and at most one of `--ref`,
  `--search`, `--tasks`, `--memory`, `--follow`, `--chapter` and `--clear`, but `--follow` takes
  `--tasks` and `--memory` (ctl_xray, rframe.c:631-697@v1.99.0); `--scope`, `--full` and
  `--budget-ms` only with `--ref`. The values:
  `--ref`'s text is 1-256 bytes of UTF-8 with no control character (C0, DEL, C1, U+200E, U+200F,
  U+202A-U+202E, U+2066-U+2069); `--scope` is exactly `session`, `project` or `all`;
  `--chapter`'s anchor is 1-128 bytes of `A-Z a-z 0-9 : _ . -`; `--budget-ms` is a whole number
  from 50 to 300 (ASCII digits). The value after one of these flags is always its value, even
  when it starts with `-`. No `--xray` flag takes a path. dch caps `--xray`'s own output (4 MiB
  for `--ref`, 1 MiB for `--chapter`); the 8 MiB ctl cap below stays the outer bound.
- **The create gate.** `--spawn`, `--revive` and `--restart` start a process, so they need `create` in `ops` (and `ctl-groups` asks the same gate),
  the same gate as 0x02 create. Prosper always allows create; `dch serve` only with
  `--allow-create`. `--xray` is read-only and not behind it.
- **The xray gate.** `--xray` runs only where the server lists `xray` in `ops`. `dch serve` lists it
  since 1.55.0. Prosper lists it while the dch ctl runs answers `--version` with at least its minimum
  (`DchCtl.xrayMinDch`), 1.91.0 since #1357: the first dch whose serve checks `--xray` as Prosper's
  allowlist above does (ctl_xray, byte-identical from v1.91.0 to v1.99.0). Prosper still leaves
  `--ref`'s grammar to the dch child (only a blank text or one starting with `-` is refused here).
  Without it (an older dch, or no version answer), a well-formed `--xray` gets `0x13 xray not
  supported by this host` and nothing runs.
- **The served verbs** (#3319): `--restart`, `--group-set`, `--stop-shell`, `--view-agent`, `--read-file` and `--tail` run
  only where their op is in `ops`, and Prosper checks them as `dch serve` 1.310.0 does, in its order and its words
  (ctl_argv, rframe.c:1028-1233@v1.310.0). After the name the words come in any order, each once, and no other flag gets
  through. An `<id>` is 1 to 63 of `A-Z a-z 0-9 . _ -` with no leading `-`, as `--ls-json` lists it; a `<path>` is 1 to
  4096 bytes with no control character and no leading `-`; a `<group>` is 1 to 255 code points with no control character
  and no leading `-` (control: the code points `name_ok` refuses). Prosper lists an op, and runs its verbs, by the
  `--version` of the dch ctl runs, asked again before each run; with a dch shim, by the shim's `compat_dch`. Unknown:
  not listed. A verb whose op is not listed gets `<verb> is not allowed`, an older serve's words for a verb it does not know.
  `--restart` with create off gets `--restart is off on this host (needs dch serve --allow-create)`.
- <a id="a-group-of-this-mac"></a>**A group of this Mac** (`ctl-groups`, #3311): Prosper makes these edits itself, as one
  made in its own window; its dch is not asked. Another order, count or flag, or no `--json` at the end: 0x13, nothing read
  or changed; with create off, 0x13 with 0x02's words. Else one JSON line on 0x31 and `exit` 0 (ok) or 1 (failed):
  `{"old","new","moved","result":"ok|failed","reason"}` for `--group-rename` (`moved`: the sessions placed in it by hand
  that went along; the answer waits for them, 60 s at most, and has 0 when dch did not tell in time or is not there) and
  `{"name","edit":"add|pattern|color|delete","result","reason"}` for `--group-edit`. With ok the names are in the host's own
  spelling. `reason`, "" with ok: `bad_name` (not 1 to 32 bytes, a `=`, a control character or text-direction mark, a leading
  `-`, blank, or `Sessions` or `History`), `no_group`, `exists`, `full` (it would be the 9th), `bad_pattern` (over 512 bytes, a
  control character or text-direction mark, or a blank one for the Sidekicks group, which would take it away), `bad_color`;
  `io_error` is in the contract, Prosper has no case of it. Names are compared ignoring case. A pattern may be `""` (a group
  filled by hand only) and may start with `-`; one that does not compile is stored and matches nothing. `--add` puts the
  group last with an empty pattern; `--delete` leaves the sessions' own by-hand places alone. A 0x34 or a close before the
  edit stops it; after it the edit stays. The client in Prosper is the menu of a group that only other Macs have, in the
  Agents window (#3344): it shows the edit at once, takes it back when `result` is `failed`, and lets the next `hosts` list win.
- **A cut `--restart` runs on** (dch's `CTL_FINISH`): killed between `/exit` and the relaunch it would leave a session
  without its agent. On a 0x34, a close, the cap or the timeout Prosper sends its dch one SIGTERM and never a SIGKILL
  (`dch serve`: a SIGKILL 660 s later). When the server stops, or Prosper quits, it gets no signal at all and ends on its own.

- **A told text** (`--tell`, #3334): after the name `--id <id>`, `--kind <kind>`, `-` and `--json`, in any order, each once and
  nothing else. `<id>` and `<kind>` are 1 to 32 of `A-Z a-z 0-9 . _ -`, not starting with `-`. The text is the input, 1 to 12000
  bytes and one LF; it is in no `argv`, and Prosper logs the verb and N only. Any other word gets `--tell takes no other word: the
  text goes on stdin`, without that word. dch's one JSON line and its exit go back whole: 0 told, now or before; 3 not told; 2
  usage; 4 the id is taken by another text. When the link drops before the 0x33 the text may be told: **the same id and the same
  text may be sent again**, it is told once.
- **Not from inside a session.** dch refuses `--tell` and `--interrupt` while `DCH_SESSION` is set. No ctl's child gets it, nor any
  name that starts so, also when the server itself was started in a session.

#### A ctl with input (0x38)

Four verbs take bytes: `--tell … - --json` (above), 1 to 12001, `--put-file <file name> --json`, 1 to 33554432 (32 MiB), and `--spawn <name> --say-stdin --json [--]
[cmd...]` and `--say <name> --say-stdin --json`, 1 to 262144 each. Their 0x30 has `"stdin": N` and exactly N bytes follow in 0x38 frames of at most 64 KiB, in order; a
client may send them right behind the 0x30. Only a 0x34 may come in between. A client that does not see the verb's op in
`ops` sends neither `stdin` nor a 0x38. Both servers (`dch serve` 1.310.0,
serve.c:1690-1780, :2120-2165, :2424-2452; Prosper #3320):
- Refused before anything runs, each a 0x13 and the FIN: a `stdin` that is no whole number (a bool, a fraction, an exponent, a
  text, null, given twice): `malformed ctl request: argv must be an array of strings, cwd a string, stdin a number`; none, 0, a
  negative one or one over the limit: `<verb> wants "stdin" with 1 to <limit> bytes`; one for any other verb: `<verb> takes no
  stdin`; one of `--say-stdin` and `--json` without the other: `--spawn takes --say-stdin and --json together`.
- The file name is 1 to 255 bytes, not `.` or `..`, with no `/`, no leading `-` and no control character. `--put-file` is exactly
  these three words; Prosper wants them in this order (`dch serve` takes `--json` first too, dch never sends it so). The file
  lands in a new private folder of the host, where it is never opened, run or overwritten; the host removes it after 7 days.
- The verb reads them from a pipe that is closed after the last of the N, and has N in `DCH_STDIN_LEN`, so it can tell a cut
  text from a whole one. A `DCH_STDIN_LEN` the server was started with never reaches a verb.
- `0x33 {"exit": 2, "why": "input"}`: more than N bytes came (or any for a verb that takes none), another 0x30 came while some
  were due (it gets the busy 0x13), or the verb said 0 without having taken all N. A verb that ends early with another exit
  keeps it.
- `"why": "timeout"` also when no byte came for 30 s while some were due, or the verb took none for 30 s while some waited.
- A 0x30 refused as busy when none are due: the N bytes behind it are dropped and the running ctl goes on. A 0x38 with no ctl
  running, or after its cut, is dropped with no frame, and never reaches the next ctl.
- A 0x34 or a close gets the 660 s grace, `input` and `timeout` 2 s; the verb's input ends after the SIGTERM.
- What the verb has not taken waits in the server's memory, never on disk. `dch serve` holds up to N in the connection's own
  process. Prosper holds about 1 MiB and then does not read the connection until the verb takes some, so a 0x34 behind unread
  bytes is seen when they are read, at the latest after the 30 s.
- Prosper runs one `--put-file` per device at a time: another connection's gets `0x13 {"code": "busy", "message": "a --put-file
  from this device is already running"}`, nothing closes, and its bytes are dropped.

Refusals, each a single 0x13 and nothing runs. Since the amendment of 2026-11-10 (`dch serve`
1.42.0) every one but the first two (busy, and `ctl needs its own connection`) is followed by the
server's FIN, on a warm connection too.
Prosper's messages:

| Cause | `message` |
|-------|-----------|
| another ctl running on this connection | `{"code": "busy", "message": "a ctl is already running on this connection"}`, byte for byte as `dch serve`; no close |
| an attached or watch connection, or a Mac-only request in flight | `ctl needs its own connection` (both servers); no close |
| not a JSON object (a NUL byte, a UTF-8 BOM), or no `argv` | `malformed ctl request: send {"argv": [verb, name, ...]}` |
| an `argv` that is not an array of strings, or a `cwd` that is not a string: of another type, given twice, a word or the `cwd` that decodes to a NUL or holds a lone surrogate escape, a `cwd` of PATH_MAX bytes or more (1024 on macOS, where Prosper runs; a Linux `dch serve`'s PATH_MAX is 4096, so it refuses from 4096) | `malformed ctl request: argv must be an array of strings, cwd a string, stdin a number` (both servers: ctl_request, v1.58.0 serve.c:1223-1233, `jstr(…, cwd, PATH_MAX)`; Prosper since #885; `stdin a number` since dch 1.308.0 and #3320) |
| fewer than 2 elements | `ctl needs a verb and its arguments` |
| more than 1024 elements | `too many arguments` |
| a verb not in the table | `ctl does not run <verb>` |
| `--spawn` or `--revive` with create off | `creating sessions is off on this host` |
| `--restart` with create off | `--restart is off on this host (needs dch serve --allow-create)` (both servers) |
| a served verb whose op is not in `ops` | `<verb> is not allowed` |
| a name starting with `-` | `a session name starting with - can't be passed to dch` (0x04's) |
| any other name `name_ok` refuses, or `serve` | `invalid session name` |
| a name with `:` | `a session name with ':' is local only` (both servers) |
| no `--json` where the table needs it | `<verb> needs --json` |
| a bad `--recent` count | `--recent wants 1..65535 lines` |
| a flag not listed for the verb | `ctl does not allow <flag> with <verb>` |
| other words a verb does not take | one line naming the verb (`--status takes nothing after the session name`, `--say needs -- before its text`, …) |
| `cwd` not an absolute path to an existing directory | `no such directory` (both servers) |
| `cwd` with a verb other than `--spawn` | `cwd is only for --spawn` |
| `--xray` without `xray` in `ops` | `xray not supported by this host` |
| `--xray` shapes | `--xray needs --json`, `--ref takes 1-256 bytes of text with no control characters`, `--scope takes session, project or all`, `--chapter takes an anchor: 1-128 of A-Z a-z 0-9 : _ . -`, `--budget-ms takes a whole number from 50 to 300`, `--xray takes one of --ref, --follow, --chapter`, `--scope goes with --ref`, … |
| dch could not be started | `dch could not be run` |
| no dch on this Mac | `dch is not available on this Mac` |

`--xray` is checked first: with `xray` off a malformed `--xray` gets `xray not supported by this
host`, not its shape error, as `dch serve` before 1.55.0 refused it whatever followed
(rframe.c:574-576@v1.54.0). `dch serve` 1.55.0+ has the op and answers its own shape errors
(ctl_xray, v1.57.0 rframe.c:609-667).

Only `no such directory`, the `:` message, the busy payload, the two connection messages and (since #885) `malformed ctl request: argv must be an array of strings, cwd a string, stdin a number` are fixed by the spec; the rest are Prosper's words, shown to the user
as written.

**Streaming.** The server sends each chunk of dch's output as dch writes it, never buffered to
the exit: `--say`, `--stop` and `--revive` write NDJSON progress (with `--json`) while they wait
for an agent, and a client shows it as it comes.

**Limits.**
- Every ctl but `--follow` and `--xray --follow`: at most **8 MiB** of stdout and stderr together, and a timeout:
  **660 s** for `--say`, `--stop`, `--revive`, `--run`, `--restart`, `--view-agent`, `--put-file` and `--spawn --say-stdin` (dch's own 600 s wait for an idle agent,
  `DCH_AGENT_TIMEOUT_MS`, plus a margin; typing into an agent with `--run` can take ~60 s: `dch serve`
  1.45.0's `CTL_LONG`, rframe.c:470, Prosper #852), **60 s** for every other verb. On either, the
  server kills its child and sends `0x33 {"exit": 2, "why": "cap"}` or `0x33 {"exit": 2, "why":
  "timeout"}`. The kill is SIGTERM, then SIGKILL to the child's process group 2 s later
  (`CTL_GRACE_MS`, serve.c:1264@v1.45.1; Prosper #852, 1 s before). Prosper's SIGTERM goes to the
  whole group, serve's to dch.
  Prosper sends output up to exactly 8 MiB, then the 0x33; no 0x31 or 0x32 follows it.
- Every 0x31 and 0x32 is within the 8 MiB send limit.
- `dch serve` 1.58.0 runs at most 2 `--xray --follow` of one session per device: a third closes
  that device's oldest as a timeout would (#202, serve.c:41-45, MAX_FOLLOW_PER_DEV :97; :100 at
  v1.99.0). Since 1.60.0 serve counts one session by its socket's inode and device as well as by
  name (kids_note, serve.c:2414-2460 at v1.61.0, :2498-2540 at v1.99.0: `svf` and `SVF` on a
  case-insensitive volume are one session, one count; QA 1.58.0 LOW-R6). Prosper counts the same
  (#1556): at most 2 `--xray --follow` of one session per device (the peer's address, as serve's),
  across its connections. A third cuts that device's oldest as a timeout does: its dch is killed and
  it ends with `0x33 {"exit": 2, "why": "timeout"}`, its connection warm (serve.c:2198-2208 at
  v1.99.0); the newer two run on. The session is its socket's inode and device, so `svf` and `SVF`
  are one and a session re-created under its name is a new one (serve also matches by name, so
  there the re-created one counts with the old); with no socket, its path. A follow that ends (dch
  exits, the client closes, a 0x34) frees its slot. A plain `--follow` is not counted, as in serve.
  Prosper does not run a cut-for follow's "dch: busy" first run once more (serve's ctl_busy).
- **`--follow`** and **`--xray --follow`** have neither limit. Each streams 0x31 until the session ends (dch exits: 0x33 with
  its real exit code) or the client closes the connection (below). The server reads dch's pipe
  only as fast as the socket takes the frames, so a slow client slows dch rather than filling the
  server's memory.
- **dch's exit ends the request** (amendment 2026-11-10, as `dch serve`'s ctl_read): once dch is
  reaped the server sends what is left in its pipes and then the 0x33. A process dch started
  that still holds a pipe holds neither the 0x33 nor the connection's ctl slot.
- **The client closes** while a ctl runs (any verb, `--follow` and `--xray --follow` included): the server sends its dch
  child SIGTERM and, if that dch has not exited by the end of the verb's grace (660 s for `--say`,
  `--stop`, `--revive`, `--run`, `--view-agent`, `--put-file` and `--spawn --say-stdin`, 2 s for the rest, none for `--restart`; see [the grace](#the-sigkill-grace)), SIGKILL
  (Prosper: to its whole process group), as for a 0x34, and sends no frame (amendment 2026-11-10,
  `dch serve`'s ctl_end). dch 1.46.0+ answers the SIGTERM as described in
  [the grace](#the-sigkill-grace). (1.1 before the amendment: SIGTERM only.)

**Connections.** One ctl in flight per connection: another 0x30 while one runs gets the busy
0x13 at once and runs nothing; the running one goes on, and a 0x34 still cancels it. After its
0x33 the same connection takes the next 0x30 (warm reuse). A cap's or a timeout's 0x33 comes from
Prosper at the cut, before its dch is reaped (`dch serve` sends it at the reap, ctl_tick,
serve.c:1603-1632@v1.73.0); until the reap the slot stays taken, and a 0x30 gets the busy 0x13 as
on serve (#1013). A `--follow` (or `--xray --follow`)
holds its slot until it ends. Since the amendment of 2026-11-10 a ctl connection stays one: once a
ctl has run on it (running or warm) it takes only 0x08, 0x03, 0x30, 0x34 and 0x38. Any other frame
`dch serve` reads whole (0x01 attach, 0x02 create, 0x04 kill, 0x05 resize, 0x06 rename, 0x07
redraw, 0x09 snapshot, 0x2e watch) gets `0x13 {"message": "a ctl connection takes only ctl
frames"}`, is not handled, and the FIN follows (a running ctl is ended as on a close). Every other
frame (0x10 input, 0x0a, a Mac-only request, an unknown type) is dropped unread, as `dch serve`
drops what it does not serve: no frame, no close. The reverse holds too: a 0x30 on an attached or
watch connection is refused (above). Closing the connection ends a running ctl (above). A connection
a ctl ran on is closed by the server once it has been idle for **300 s**: no frame from the
client and no reply from the server for 300 s, and no ctl running. (1.1 before the amendment
let a ctl share a connection with an attach.) `dch serve` 1.45.0+ closes such a connection after
**30 s** instead once its slots run short (serve.c:1990, :2331@v1.45.1): a peer holds 8 of its 16
connections or 32 of the 64 are in use. That is sticky for the connections open then. A ctl a close
cut holds its slot there until its dch is reaped (serve.c ctl_wait). Prosper has no connection slots, per peer
or in total, so a warm connection holds nothing another one waits for: it idles 300 s whatever the
count (#852).

**The gate.** The same as attach: the peer address and owner check, decided before any byte is
read (see [Transport and trust](#transport-and-trust)); a refused peer's 0x30 is never read. No
other setting gates ctl on Prosper. "Run commands from iPhone" gates only the `commands` frames
(0x28, 0x29); attach input (0x10), 0x04 kill and 0x06 rename are gated by nothing else, and
ctl's verbs that type into a session (`--send`, `--run`, `--keys`, `--say`) or change one (`-k`,
`-m`, `-d`, `--stop`, `--pin`, `--unpin`, `--forget`) follow them. `--spawn` and `--revive` follow
create. `--xray --clear` (it empties a session's xray ring) has the same gate: it runs only for
the owner's devices, as on `dch serve`, whose whois gate refuses another user's node before any
ctl is read (`not_owner`, nothing run: tests/serve_test.py:309-319@v1.99.0). Prosper #1562 pins it
for every identity the owner check refuses.

**The dch client** (dch's, noted here for the reader): for `host:name` it exits 0-3 with the
host dch's own code; 4 when the host refused the connection (the gate); 6 when the host lacks the
op (`dch: <host>: does not support <verb> (needs dch serve 1.41+)`, or
`(needs dch serve --allow-create)` for `--spawn`); 7 unreachable (`dch: <host>: unreachable:
<why>`); 1 on a 0x13 (`dch: <host>: <reason>`). `-a` keeps the 1.40 codes. The client refuses
a flag that is not allowlisted before it connects.

#### The SIGKILL grace

After a 0x34's SIGTERM, or a close's, the server waits for dch to exit before it sends SIGKILL:
**660 s** for `--say`, `--stop`, `--revive`, `--run`, `--put-file`, `--spawn --say-stdin` and `--view-agent` (it first puts Claude's view back), **2 s** for
every other verb but `--restart`, which gets no SIGKILL from Prosper (#3319, see above). A dch reaped
inside the grace gets no SIGKILL. The long grace is there because these verbs clean up after the
SIGTERM, and a SIGKILL partway through would leave the session half-typed or paused:
- dch 1.46.0+ stops `--say`, `--run` and `--revive` at a safe point on a first SIGINT, SIGTERM or
  SIGHUP. Nothing more is typed and no Enter is pressed. Text already typed is taken back with
  Ctrl-U, and a paste may first get up to `DCH_AGENT_LAND_MS` (30 s by default) to paint. These
  verbs then exit 1 with `interrupted`, `withdrawn` (an Enter landed late) or `draft_left`. A
  second signal exits at once (128 + the signal).
- `--stop` answers the SIGTERM by leaving the session running and typing its resume message to an
  agent that was still waiting to pause. That typing waits for the composer to empty and retries
  Enter, so with a busy Claude it can take tens of seconds.

660 s bounds that clean-up. It is `dch serve`'s `CTL_LONG_MS`, the timeout of `--say`, `--stop`,
`--revive`, `--run`, `--restart` and `--view-agent` (see Limits).

`dch serve` 1.45.1+ has the same rule: 660 s for these verbs on a 0x34 or a close, 2 s
(`CTL_GRACE_MS`) for every other verb. A cap or timeout gets 2 s on both servers (see Limits).
While the server stops, every cut gets 2 s whatever the verb (but `--restart`: no signal, both servers), and a SIGKILL already pending after a
0x34 comes no later than 2 s from the stop (serve.c:1261-1267, :1502-1503@v1.54.0). Prosper does the
same for the connections open when Remote Terminal is turned off (#852). A dch is never signalled
twice on either server: a ctl already cut (by a 0x34, a timeout or a cap) gets no second SIGTERM from
a close or a stop, only the earlier SIGKILL (serve.c:1827-1828@v1.54.0, Prosper QA #729 F1), since
dch exits at once on a second signal and would skip its clean-up. One difference: a ctl whose
connection closed before the stop keeps the grace it was cut with on Prosper (its timer runs on in
the app, and the server no longer holds the connection), where `dch serve` shortens it to 2 s. The
client sees none of this: it has closed by then.

## Mac-only frames (Prosper)

Each is sent only while its op is listed and gets exactly one final reply (0x13 on any
failure, the message written for the user). For which ones allow one in flight, see
[Connections](#connections). Exception: 0x0a answers 0x14 even when Prosper could not read the
bytes as an image (see [M11](#known-gaps)); its gate is `paste_image` or a Prosper server (see
[`ops`](#ops-what-a-client-may-send)).

| Type | Name | Request | Reply | Op |
|------|------|---------|-------|----|
| 0x0a | putClipboard | raw image bytes | 0x14 (empty), after the Mac's pasteboard holds it; also when the bytes are not an image (M11) | `paste_image` (the phone sends it on the attached connection before ctrl-V) |
| 0x0b | history | empty or `{}` | 0x1b `[{name, alias?, end, last_seen, started, runtime, cwd?, command?, agent_name?, takes, pinned?, end_from?, end_command?}]` | `history` |
| | | | | `end_command` (Prosper #937, additive, an older phone ignores it): present only when `end` was a signal sent by a process with a command; the whole sender command as dch recorded it (argv joined by spaces, so a path with a space is not split), control and format characters dropped, blanks folded, at most 120 Unicode scalars (Prosper #1332; cut between whole characters, so at most 480 UTF-8 bytes; dch itself records at most 120 bytes). `end_from` is unchanged: the first word's basename. |
| 0x0c | revive | `{"name"}` or `{"all": true}`, plus `"no_message"?: bool` | 0x14 `{"names": [string], "message"?}` | `revive` (`revive_no_message`) |
| 0x0d | restart | `{"names": [string]}` or `{"all": true}` | 0x14 `{"names"}` | `restart` |
| 0x0e | stop | `{"names": [string]}` | 0x14 `{"names"}` | `stop` |
| 0x0f | library | empty, `{}` or `{"etag": hex}` | 0x1c `{etag, unchanged: true}` or `{etag, snippets, quicklinks, errors?}` | `library` |
| 0x24 | pin | `{"name", "pin": bool}` | 0x14 `{"names"}` | `pin` |
| 0x25 | forget | `{"name"}` | 0x14 `{"names", "message"?}` | `forget` |
| 0x26 | forgetAll | empty or `{}` | 0x14 `{cleared, skipped, failed}` | `forget` |
| 0x2c | putPhoneSnippets | `{device_id, device_name?, hash, snippets}` | 0x14 `{count, hash}` | `snippets_put` |
| 0x2d | sidekickSync | `{"pattern": string, "updated": int ms}` | 0x14 `{pattern, updated}` (the newer wins) | `sidekick` |
| 0x2f | groupsSync | `{}` reads; `{"groups": [{id, name, pattern, color?}], "updated": int ms}` writes (unknown keys ignored) | 0x14 `{groups, updated}` (the winner: the newer `updated` wins, a tie keeps the Mac's; `groups` in match order, `[]` = no split, `updated` 0 = never edited) | `groups` |
| 0x15 | clipboardList | `{limit?: 1-100, before?: id, since?: ISO8601}` | 0x1d `[{id, date, kind, source, size, text?, thumb?, name?}]` | `clipboard` |
| 0x16 | clipboardItem | `{id, offset?, max_side?}` | 0x1a `{id, date, kind, source, size, sha256, name?, mime?}`, 0x10 chunks (≤1 MiB), then 0x14 | `clipboard` |
| 0x17 | putClipboardText | `{"text"}` | 0x14 | `clipboard` |
| 0x22 | addClipboardHistory | `{"items": [..]}` (≤100) | 0x14 `{added, skipped}` | `clipboard` |
| 0x23 | clipboardUpload | `{id, date, kind, source: "iPhone", size, sha256, name?, mime?, live?}`, then 0x10 chunks | 0x14 `{added}` or `{skipped}` | `clipboard` |
| 0x1e | models | empty or `{}` | 0x27 `[{id, name, loaded}]` | `chat` |
| 0x1f | chat | `{model?, messages: [{role, content}], max_tokens?}` | 0x20 `{text}` deltas, then 0x21 `{stop}` | `chat` |
| 0x28 | commands | empty or `{}` | 0x2a `[{id, title, subtitle?, ext, argument?, icon?}]` | `commands` |
| 0x29 | runCommand | `{id, argument?}` | 0x2b `{text, detail?}` | `commands` |
| 0x36 | signIn | `{"v": 1, "do", …}`, see [below](#0x36-signin-gate-signin_passkey) | 0x14 `{v, …}`, or 0x13 `{message, code, why?}` | `signin_passkey`, on 8772 only |
| 0x39 | web | `{"v": 1, "do", "session", …}`, see [below](#0x39-web-gate-web_blocks-web_carry) | 0x14 `{v, …}`, or 0x13 `{message, code}`; after a `carry` 0x10 and 0x3a | `web_blocks`, `web_carry` |
| 0x3a | webEnd | empty, both directions: this side sends no more | | `web_carry` |
| 0x3b | webPicture | the answer to a 0x39 `look`: a head of 30 bytes and the picture, see [below](#0x3b-webpicture-gate-web_look) | | `web_look` |

#### 0x2f groupsSync limits (#1756)

Every write must be well formed, with at most 8 groups (the Mac stops reading at the 9th) and each
`id` 1-64 ASCII `[A-Za-z0-9_-]`: a bad `id`, a wrong type or a missing key gets the malformed
message. The other limits are checked only when the phone's write wins (a newer `updated`), as
0x2d's cap, so an echo of the Mac's own list never fails on them (#1777): `name` 1-32 UTF-8 bytes
(trimmed), no `=` or control characters, unique case-insensitively; `pattern` at most 512 UTF-8
bytes, and it may be blank (a group filled by hand only, #2069); `id` unique. `color` is `"#rrggbb"`, or `""` for
Automatic; left out, null or anything else keeps the Mac's own pick and never fails a write (#2061). In an answer each group's
`color` is the `"#RRGGBB"` the Mac shows for it. Exactly one reply: 0x14, or 0x13 `{"message"}` with one of:

- `malformed groupsSync request: send {} to read, or {"groups": [...], "updated": <ms>}`
- `more than 8 groups`
- `group name must be 1-32 UTF-8 bytes without = or control characters`
- `group pattern over 512 UTF-8 bytes`
- `duplicate group id or name`

A 0x14 with `"message"` is a partial success: done, with a line for the user. 0x25 forget sends one
when it kept pinned records. 0x0c revive sends one (#861) when dch revived a session but did not
send its resume message. dch 1.58.0+ ends each `--revive --json` result with `"running": bool`
(rv_json_final, dch.c:10093-10101@v1.58.0; #886): then a failed result of the message step
(`withdrawn`, `draft_left`, `interrupted`, `not_idle`, `prompt`, `draft`, `queued`, `no_screen`,
`not_submitted`, `not_typed`; revive_message, dch.c:10324-10377) counts when `running` is true, and
`running` false is a failure. A line without the field, or with one that is not a JSON bool (older
dch), counts `withdrawn` and `draft_left` only (dch.c:9694-9699@v1.47.0), byte for byte as before.
That session is in `names` under its `as` name, and `message` is `<name>: Resumed as <as>; the resume
message wasn't sent` (`Resumed;` when `as` is the name; `draft_left` and `not_submitted` end `...; the
resume message may still be in Claude's input, not sent`), one per session, joined by `; `. A revive
`{"all": true}` whose other failures are all names dch 1.54+ no longer starts (`not_started` for a name
that begins with `-`) is a 0x14 too when at least one session resumed, its `message` the island's tally
(`1 resumed, 1 session has a name dch can no longer start`; #886). With nothing resumed it stays the 0x13
with that tally, since an ok with no names would leave the phone's button doing nothing. When a session's
message was not sent too, `message` keeps its per-session lines and that sentence follows them (`a: Resumed;
the resume message wasn't sent; 1 session has a name dch can no longer start`; Prosper #951, the tally before).
Each socket dir runs its own `--all`: a dir that exited non-zero with no failed result line makes the whole
answer the 0x13 even beside such lines, its summary ending in that dir's `failed: dch: …` or `failed (exit N)`
(`1 resumed (1 resume message not sent), failed (exit 2)`; Prosper #951, an ok before). A client that
ignores `message` still gets the right names.

#### 0x36 signIn (gate: `signin_passkey`)

Prosper #3254, on [port 8772](#port-8772-the-same-frames-inside-tls) only. A sign-in with a passkey that an agent on the Mac asked
for, answered on the person's iPhone: the phone opens the page's target, gets the question of the page, asks the person, and sends
the answer. 0x37 is kept free for it; dch keeps both types free.

**When to send it.** Only when `signin_passkey` is in the `ops` of the 0x18 that came on this very connection to 8772. On 8771, on a
Prosper without the word and on a `dch serve` the frame is dropped **without an answer**, so a client also gives every request a time
limit of its own: 25 s for a `wait`, 10 s for the others. No build lists the word yet.

**Who gets an answer.** Only the iPhone the person let in, and only while the person has the switch on. Everybody else on 8772 gets the
code `off` for whatever they send but `confirmed`, a request or not: other devices of the same user, and a device the Mac could not look up
in the tailnet.

**Request:** `{"v": 1, "do": string, …}`, at most 64 KiB. A longer length prefix gets the code `too_large` and a close, on the header
alone. `v` is looked at before `do`: a higher one gets `version`. Unknown keys are ignored; a missing key or a wrong type gets
`bad_request`. Bytes are base64url without `=`. One request at a time on a connection; a second one gets
`0x13 {"message": "busy with an earlier request"}`. No refusal but `too_large` closes the connection.

| `do` | Keys | Reply (0x14, always with `"v": 1`) |
|------|------|-------|
| `list` | | `{on: true, requests: [{id, kind: "passkey", target, session, asked, state, until?}], logins: [{id, target, session, state, since, until?}]}`: the open requests, the one whose turn it is first, and what is signed in |
| `open` | `id`, `target: {name, start, sites, signin, parts, strict}` | the state. The target as the phone holds it; all six keys. Sent again: the same reply, no second page |
| `wait` | `id`, `seen?` (the last `n`) | the state, with `question` while one is open: at once when `n` is not `seen` or the request is over, else at the next change, at the latest after 20 s |
| `answer` | `id`, `q`, `key`, `clientDataJSON`, `authenticatorData`, `signature`, `userHandle?` | the state. `userHandle` absent or empty: none |
| `refuse` | `id`, `quiet?`: `15m` or `day`; or `q` and `why`: `no_passkey` or `not_a_site` | the state. `quiet`: no new request from this Mac that long, whatever its target (without the key `15m`), and those that wait are refused too |
| `end` | `login` or `all: true`, exactly one | `{ended, left}`: how many ended, and how many could not be closed and stand in the list still |
| `switch` | `on: false` | `{on: false}`. `true` gets `bad_request` with `why` `only_off`: only the Mac turns it on |
| `confirmed` | `key`: the 43 characters of the hash of the Mac's key, or `""` | `{confirmed}`: `offered`, `on` or `none`, see below. The one word of a device that was not let in |

- **Confirmed** (Prosper #3486): the phone says that it checked the key of this Mac, with the hash it confirmed (the `tls` of the 0x18). It
  lets nobody in: the person sees the device's name in Settings on the Mac and turns the switch on for it.
  `{"v": 1, "do": "confirmed", "key": "<hash>"}` gets `{"confirmed": "offered", "v": 1}`, or `"on"` when this device is the one that was let
  in. `on` says only that: sign-ins can still be unavailable, with the browser pane switched off for example. The Mac holds an offer in memory, three at most, until it restarts or has a new key, so a phone says it again on a later connection.
  Another hash than the Mac's gets the code `off` with `why` `other_key`, and `off` alone while the Mac cannot compare.
  `{"v": 1, "do": "confirmed", "key": ""}` takes the word back and gets `{"confirmed": "none", "v": 1}`. That, and another hash, turn the
  switch off when they come from the device that was let in, and everything it opened ends; from any other device only its own offer goes. The
  reply does not say which it was. While the Mac cannot read whom it let in, because its keychain is locked for example, the reply to `""` is
  the code `off` for every device: what was allowed before may count again later, so the phone sends its person to the Mac's Settings. A missing `key`, another type and another length get `bad_request` and change nothing. A device the Mac
  could not look up in the tailnet gets `off`, for this word too.
- **The state:** `{id, n, state, until?, person?}`. `n` grows with each change. `until` is when the state runs out, in whole seconds since 1970.
  `person: true`: the page wants a person at the Mac. `state` is `waiting`, `page`, `question`, `sent` or `signed_in` while it
  goes on; any other word is an end. A client treats a word it does not know as an end.
- **The question:** `{q, origin, rpId, challenge, allow, uv: "required", until}`. `allow` holds the ids of the keys the page takes; empty: any.
  The phone checks `origin` against the sites of its own target before it asks the person.
- **Again on a new connection.** A phone that slept sends the same `wait` or `answer` again, with the same `id` and `q`. A question that
  was answered takes the answer again and changes nothing, until the request ends; then it is `gone`.
- **A refusal** is `0x13 {"message", "code", "why"?}`. `code` is one of these; `why` is one word more, for some:

| `code` | Means |
|--------|-------|
| `off` | not for this device, or switched off |
| `gone` | no such request or question, or it is over |
| `other_device` | another iPhone opened it |
| `busy` | another request has its turn |
| `too_large` | over 64 KiB; the connection closes |
| `bad_request` | not a request, a target or an answer this version takes |
| `version` | a `v` this version does not know |

- **The push.** When a request's turn comes the Mac posts it once to the relay (`kind` `signin`), with nothing but
  `{"for": id, "origin_ts": seconds}`. It says that something waits; what, the phone reads with `list`. Without a push the
  request is in the list all the same.

#### 0x39 web (gate: `web_blocks`, `web_carry`)

Prosper #3516, on both ports. A page in a browser block of the Mac, on a device of the same person: the device lists the blocks of a
session, asks for the address of one, and has its connections to that page carried to the page's port on the Mac. Only an `http` page
of `127.0.0.1`, `localhost` or `::1` can be carried. Of every other page the iPhone the person let in gets pictures: [0x3b](#0x3b-webpicture-gate-web_look). dch keeps all three types free.

**When to send it.** Only when the words are in the `ops` of the 0x18. Prosper lists them for a device that the owner check named, and
never for one it could not look up (`not_you`). A Prosper without the words drops the frame **without an answer**.

**Request:** `{"v": 1, "do": string, "session": string, …}`, at most 64 KiB. A longer length prefix gets the code `too_large` and a close,
on the header alone. `session` is the exact name of a session in the folder that Remote Terminal serves. Unknown keys are ignored.

| `do` | Keys | Reply (0x14, always with `"v": 1`) |
|------|------|-------|
| `list` | | `{blocks: [{block, title, address, way, state, strict, mine, taken}]}` |
| `open` | `block` | `{address, host, port}`: the whole address, which can hold a key. Keep it out of logs and history |
| `carry` | `block`, `port` | nothing more; from here the connection is a pipe, see below |

- **A row of the list:** `address` is scheme, host and port alone. `way` is `page` (it can be opened and carried), `picture` (a page, but not
  one that can be carried) or `none`. `state` is `loading`, `page`, `failed`, `crashed` or `unloaded`. `strict`: nothing of the page is
  kept. `mine`: the person opened it, not an agent. `taken`: the person has taken the page over from the agent.
- **A page the person has not shared** with their agents is listed, opened and carried only for a device whose system in Tailscale
  is `iOS` or `iPadOS`, and on 8772 for the iPhone that may `look`. For every other device there is no such block: `no_block`, and no row.
- **`address` of `open`** is what the block was opened with while that is still the page on screen and the page has taken the fragment
  out of its address; otherwise the address on screen. It never has a user or a password.
- **The check.** Each `open` and each `carry` is checked anew, in this order: the browser pane is on (`off`), the device (`not_you`), the block
  (`no_block`), the page (`no_page`, `not_here`), and for `carry` the port (`moved`; 80 where the address has none). The port is only
  compared: what is dialled is the Mac's own. `carry` is checked once more after the dial, before a byte passes.

**A carried connection.** Each connection of the device's web view is one connection here with one `carry`, and carries nothing else,
before or after. It may follow a `list` or an `open` that was answered.

- After the 0x14 both sides send the bytes as they are in 0x10, at most 64 KiB each; a longer one closes the connection on its header. An
  empty 0x3a says that this side sends no more; the other direction goes on. A 0x3a with bytes closes the connection.
- The device may send **one** 0x10 and a 0x3a right behind the `carry`, before the answer. A second 0x10 closes the connection. What was
  sent is thrown away when the carry is refused.
- When both sides have sent a 0x3a the Mac closes. **A connection that closes without a 0x3a from the other side was cut**: the
  server's reset, a page that is gone. The device must pass it on as a reset, never as an end, or half an answer looks whole.
  The FIN of the device closes at once: a half close is the 0x3a alone.
- One piece is under way each way. The Mac reads the page's port again only when the link took the last piece, and the link only when
  the port took it.
- **It is cut** when the block is closed, crashes, is unloaded, or goes to another scheme, host or port, when a page that was shared is
  no longer shared (not for a phone), when the browser pane is turned off, and when Remote Terminal serves another folder. A reload
  and another page of the same port cut nothing.
- **Times.** The port has 5 s to accept (`no_answer`). A piece that is not taken for 60 s closes the connection, on either side.
  Silence never does: a long poll may wait as long as it likes. For Prosper's keep-awake it counts as an attached client only while the
  device sends on it.
- **Limits:** 16 carried connections for a block, 32 for a device, 64 in all; the next gets `full`. A connection that ends, however it
  does, frees its place.

**A refusal** is `0x13 {"message", "code"}`, and the connection closes, but for `busy`:

| `code` | Means |
|--------|-------|
| `off` | the browser pane is off on the Mac |
| `not_you` | the Mac could not check this device; nothing of the request was read |
| `no_block` | no such block in this session, or not for this device |
| `no_page` | the block has no page now, it crashed, or a sign-in runs in it |
| `not_here` | not an `http` page of this Mac |
| `moved` | the block is at another port now: `list` or `open` again |
| `full` | a limit |
| `no_answer` | nothing listens at the page's port |
| `busy` | an earlier request runs; the connection goes on |
| `bad_request` | not a request this version takes |
| `version` | a `v` this version does not know |
| `too_large` | over 64 KiB |

A 0x39 on a connection that does something else (an attach, a watch, an upload, a chat, a sign-in) gets 0x13 `a browser page needs its own
connection` and that goes on; on a ctl connection it is dropped unread. Any other frame on a carried connection gets 0x13 `a connection
that carries a page takes only its data and its end`, and the close. A 0x3a without a `carry` is ignored.

#### 0x3b webPicture (gate: `web_look`)

Prosper #3519, on 8772 only. What a page in a browser block looks like on the Mac. A `look` changes nothing on the page; what the person does there is an
[`act`](#act-of-0x39-gate-web_look).

**Request:** a 0x39 `{"v": 1, "do": "look", "session", "block", "after"}`. `after` is the number of the picture the device has, a whole number from 0 to
4294967295; 0 or missing: none. **One request, one reply**, then the same connection takes the next `look`:

- **0x3b** as soon as there is another picture than that one. A device that has none, or names another number than the last one it was sent, gets one at once.
- **0x14 `{"v": 1, "same": true}`** after 20 s without a change, or when a newer `look` of the same device for the same page came. Ask again.
- **0x13 `{message, code}`** and the close, as for the other requests of 0x39.

**The payload of 0x3b:** a head of 30 bytes, then the picture to the end of the frame. All numbers are big-endian.

| At | Bytes | What |
|----|-------|------|
| 0 | 1 | the version of this head, 1. With another one the device shows nothing |
| 1 | 4 | the number of the picture, unsigned, never 0. Only whether two are equal means something |
| 5 | 1 | the form: 1 JPEG, 2 PNG |
| 6 | 4 | width in dots, unsigned |
| 10 | 4 | height in dots, unsigned |
| 14 | 4 | the scale: picture dots for each point of the page on the Mac, times 65,536, unsigned |
| 18 | 4 | how far the page is scrolled to the right, in points, signed |
| 22 | 4 | how far it is scrolled down, in points, signed |
| 26 | 4 | the number of the page, unsigned: another one when another document came |
| 30 | | the picture, 4 MiB at most |

A PNG of 1,568 × 980 dots at scale 1.25, number 7, scrolled by -2 points, page 3, begins `01 00000007 02 00000620 000003d4 00014000 00000000 fffffffe 00000003`.

- **The picture** is the visible part of the page, at most 1,568 dots on the longer side: a JPEG while the page changes, and one PNG with a number of its own once it stood
  still for half a second. A PNG over 4 MiB is not sent. A password field shows dots; a secret that the page shows as text is in the picture.
- **Keep it in memory alone,** on the device too: no file, no log, no thumbnail.
- **The iPhone the person let in** is a device in Tailscale, not our app: any app on that iPhone that speaks this protocol counts as it.
- **How often:** the Mac looks at the page 4 times a second while a request waits. Without a request it does not look.
- **The check,** in this order: the browser pane is on (`off`), the device and the port (`not_you`), pictures are on (`off`), it is the iPhone the person let in
  (`not_you`); only then the request is read (`bad_request`, `version`), and then the block (`no_block`) and its page (`no_page`: also while a sign-in runs in it and while the
  Agents window on the Mac is closed). It is asked again all the while and right before the picture goes. A page that cannot be drawn for 5 s gets `no_answer`.
- **A connection that asked for a picture** takes only 0x39 from then on, and no `carry`: everything else gets 0x13 `a browser page needs its own connection`, and the
  connection goes on. For the keep-awake of Prosper it counts only while the device sends on it.

#### `act` of 0x39 (gate: `web_look`)

Prosper #3520, on 8772 only. The person taps, scrolls or types on the page whose picture they see, and gives it back to the agent. Who may `look` may `act`, by the
same check in the same order; it is asked again right before anything reaches the page.

**Request:** a 0x39 `{"v": 1, "do": "act", "session", "block", "n", …}` with the number of the picture the person saw (not 0) and **exactly one** of these. Another
key, or two of them, is a `bad_request`, so nothing is half understood.

| Key | Value |
|-----|-------|
| `tap` | `{x, y}`, in points of the page on the Mac (picture dots divided by the scale) from the top left of the picture |
| `scroll` | `{x, y, dx, dy}`: where, and how far the page goes to the right and down, 10,000 points at most |
| `text` | 1 byte to 16 KiB of UTF-8, with `mark` |
| `key` | `enter`, `tab`, `escape`, `backspace`, `left`, `right`, `up` or `down`, with `mark` |
| `give` | `true`: the page is the agent's again |

**Reply:** 0x14 `{"v": 1, "act": word}`, and the connection goes on:

| `act` | Means |
|-------|-------|
| `done` | with `taken`: whether the person has the page now and can give it back. After a tap or a key also `field`: `text`, `password`, `email`, `number` or `none`, the kind of the field that has the focus and never what stands in it, and but for `none` its `mark` |
| `stale` | nothing was done: the picture is of another document, or another field or none has the focus. For a tap also: see [an older picture](#a-tap-on-an-older-picture); with `taken: true` the person has the page now all the same, and can give it back. For `give`: the page was used at the Mac since, or this device was not told that the person has it |
| `in_use_there` | the person uses the page at the Mac, or did within the last 3 s. A tap under way is let go beside the page |
| `later` | not pressed: it would open a menu on the Mac (a list, a date, a colour, a player with controls), or the Mac cannot tell, as in a frame of another site |
| `busy` | another `act` on the page runs, or what an agent does there did not end |

A refusal is 0x13 and the close as for `look`; `bad_request` also for a place outside the page, and `no_answer` when the page hangs: a text is then not typed any more, a
tap or a key can still reach the page.

- **`mark`** is good for one field alone, while it has the focus and is of the same kind. Every tap and every key answers with a new one and ends the one before, so after `tab` the next text goes on with the mark of that answer.
- **An `act` without a reply** may have been done. Never send it again: show the newest picture and let the person decide.
- **Beside a `look`:** an `act` may be sent while a `look` of the same connection waits. Its reply has `act`, so the two cannot be taken for one another; the next
  picture follows at once. One `act` at a time: a second gets 0x13 with the code `busy`, and the connection goes on.
- **Taking over.** A tap, a text or a key takes the page from the agent like a click at the Mac; a scroll does not. Only `give` or the person at the Mac gives it back, closing the
  connection does not. `give` needs no present picture.
  A tap that moves the page, already when the button goes down or only when it is up, is a tap all the same:
  `done` with the field `none`, and the page it led to is the person's until `give` (Prosper #3681).
- **It opens nothing on the Mac:** no file panel, no window, and the keyboard of the Mac stays where it is. Where a page wants a new window after a tap or a key
  (`window.open`), its address loads in the same block, by GET and one for each press; the next picture has another page number.
- **The text** is in no log, no list and no answer. Keep it out of them on the device too.

##### A tap on an older picture

Prosper #3672. Right before the button goes down the Mac compares the page with how it stood when picture `n` was made. Only for `tap`.

| What is other | Reply | The page |
|---------------|-------|----------|
| its size or zoom, or it is scrolled more than 8 points away; or `n` is not among the last 16 pictures this device was sent of this document | `{"v": 1, "act": "stale"}` | not taken for this tap |
| it was scrolled since, from the iPhone or with the wheel at the Mac, also where only a box inside it moved; or `n` was begun less than 500 ms after such a scroll (Prosper #3681) | `{"v": 1, "act": "stale"}` | not taken for this tap |
| an agent acted on it since (a click, a text, a key, a choice, a scroll, an address), or while the picture was made | `{"v": 1, "act": "stale", "taken": true}` | the person's, until `give` |

The last goes before the others. The agent is out then, so a tap on the next picture goes through. A page that changes by itself, an agent that only reads and a newer picture
as such make no tap stale. When the page looks the same after the agent's act or the scroll, picture `n` counts as made now at the Mac's next look (within 250 ms while a `look` waits; after a scroll once its 500 ms are over), and no
new one comes. A device that does not know `taken` beside `stale` reads `stale`, which is right too.

A clipboardUpload, a chat and a watch each need a connection of their own; such a connection
never attaches. A 0x23 or 0x1f on an attached connection gets 0x13
`clipboardUpload needs its own connection` / `chat needs its own connection`.

## Golden frames

`golden/*.json` holds language-neutral fixtures for the core subset, and `golden/run.py`
(Python 3, stdlib only) runs them against `host:port`:

```
python3 docs/protocol/golden/run.py 100.x.y.z:8771             # read-only fixtures
python3 docs/protocol/golden/run.py 100.x.y.z:8771 --mutating  # also 07, 08, 12, 14-16, 18, 26-29, 31-39, 42, 44, 45, 47: they run dch
python3 docs/protocol/golden/run.py 100.x.y.z:8772 --tls HASH  # inside TLS; HASH is `tls` of the 0x18 reply
```

With `--tls` each connection compares the key the server shows with HASH before it sends a frame. Another key, or a
certificate that cannot be read, ends the run with a `WRONG KEY` line and exit code 3; a port that does not speak TLS is a
refused handshake, exit code 2. It needs a Python whose `ssl` module has TLS 1.3, which macOS's own `/usr/bin/python3` has not
(it says so, exit code 2); without `--tls` any Python 3 does.

Without `--mutating` the runner skips, and prints as SKIP, every fixture marked `mutating`:
07 (kill runs `dch -k`), 08 (rename runs `dch -m`), both on a name no session should have, and
12, 14 and 15 (each attach starts a session, `golden-776`, `golden-776-14` and `golden-776-15`,
and each cleanup kills its own; 15 ends it by typing `exit` and ^D into it), 16 (a 0x02
create of `golden-776-16`, killed by its cleanup), and 18 (its setup creates `golden-838-18`,
then reads it with ctl `--read`; its cleanup kills it), and 26-29 (each setup creates its own
`golden-841-<n>` and each cleanup kills it), and 31 and 32 (an id-shaped attach name and rename
alias: refused by a conformant server, but one without the check would run dch), and 33 and 34
(#863: a dash name with an id-shaped alias gets the `-` message; an id-shaped attach name padded
with `\t` and `\r` gets `invalid session name`; one without the checks would run dch), and 35
(#877: an attach to `-golden-877` gets the `-` message; one without the check would run dch), and 36
(#879: a create whose name holds U+2028 gets `invalid session name`; one without the check would
start the session), and 37 (#885: an attach to `golden-885`, then a 0x07, which must bring more
output once the attach's repaint has drained: the re-armed client's repaint; its cleanup kills it),
and 38 and 39 (#885: an attach whose object follows a UTF-8 BOM gets `malformed attach request`,
one giving `name` twice `attach needs a session name`; one without the checks would start the
session, which each cleanup kills), and 42 (#1136: an attach whose object ends in a trailing comma
gets `malformed attach request`; its cleanup kills `golden-1136-42`). 43 (#1136, read-only) sends
a 0x01 header one byte over 64 KiB and wants `frame too large`, then the close. Run `--mutating` only against a test server, never a host with sessions someone uses.

17-25 are the `ctl` set (#838), each `requires_op` `ctl`: 17 a server listing `ctl` speaks proto
1.1 or later; 18 a `--read` round trip (0x31, then 0x33); 19 a flag off the verb's allowlist,
20 a name starting with `-`, 21 a one-element `argv`, each a 0x13; 22 `--spawn` and 23
`--revive` refused while `create` is not in `ops` (`unless_op`, so they run only against a
server with create off: a `dch serve` without `--allow-create`, or Prosper's test server with
its create seam off); 24 `--spawn` with a `cwd` that does not exist (needs `create` too); 25 a
name with `:` (`a session name with ':' is local only`). A conforming server runs nothing for 19-25,
and since the amendment of 2026-11-10 closes the connection after each of their 0x13s. 40 and 41
(#885) are ctl refusals too: an `argv` given twice gets `malformed ctl request: argv must be an
array of strings, cwd a string, stdin a number`, and a request behind a UTF-8 BOM `malformed ctl request: ...`
(the rest of its words are each server's), each then the FIN.

26-30 follow `dch serve` 1.42.0 (#841; its goldens 40-42 and 32): 26 a 0x34 with no ctl running
is ignored and the connection still runs a 0x30; 27 a 0x34 during a `--follow` ends it with
`{"exit":2,"why":"cancel"}` byte for byte, a second 0x34 is ignored and the warm connection runs
the next 0x30; 28 a 0x30 during a `--follow` gets the busy 0x13 byte for byte, and a 0x34 then
cancels the running one; 29 a 0x09 on a warm ctl connection gets `a ctl connection takes only ctl
frames` and the FIN; 30 (`unless_op` `xray`) a malformed `--xray` gets `xray not supported by this
host` and the FIN. 26-29 `requires_op` `ctl-cancel` and `create`. dch's 43 (the 300 s idle close)
needs the server's idle lowered, which a runner cannot do; Prosper's unit tests pin it.

44-47 are the `--xray` set (#1562), each `requires_op` `ctl` and `xray`, the 0x30 byte for byte: 44
`--xray <name> --json` and 45 `--xray <name> --clear --json` on a session the setup creates (0x31,
then 0x33 with dch's exit; 45 is run only from the owner's device, as any runner that got in is); 46
`--clear` without `--json` gets `--xray needs --json (the view is client-side only)` byte for byte and
the FIN; 47 a 0x34 during `--xray <name> --follow --json` gets `{"exit":2,"why":"cancel"}` byte for
byte, and a second 0x34 is ignored. 44, 45 and 47 need `create` too (47 `ctl-cancel` as well) and are
mutating; each cleanup kills its `golden-1562-<n>`.

48-51 are the 0x36 set (#3254): 48 (`unless_op` `signin_passkey`) a 0x36 where the word is not listed gets no frame, and the
connection still answers a 0x03; 49 to 51 `requires_op` it: 49 a device that was not let in gets the code `off` for a
request and for what is none, 50 a length of one byte over 64 KiB gets the code `too_large` and the close, 51
(#3486) a `confirmed` with another hash than the Mac's gets the code `off`.

54 and 55 are of `look` (#3519): 54 (`requires_op` `web_blocks`, `unless_op` `web_look`) a device that may not look gets `not_you` or `off` and the
close, 55 (`requires_op` both) an `after` below 0 gets `bad_request` and the close.

56 is of `act` (#3520, `requires_op` both): two things to do get `bad_request` and the close.

57 is of `act` too (#3672, `requires_op` both): a tap on a picture the device was never sent is not pressed. It gets `stale`, or the code of a refusal where there is no such
page. Its `sample` is the reply after an agent acted, which needs a page and an agent, so `run.py` does not ask for it.

52 and 53 are of 0x39 (#3516), both `requires_op` `web_blocks`: 52 a `do` nobody knows gets `bad_request` and the close (`off` where the browser
pane is off), 53 a length of one byte over 64 KiB gets `too_large` and the close.

58-60 are the two forms of dch 1.320.0 (#3669), each `requires_op` `ctl` and each a 0x13 and the FIN with nothing run, also on an older server, which
refuses the form: 58 `--say <name> --say-stdin --json` with a `stdin` of 262145, 59 the same with none, 60 `--revive <name> --json --model -x`.

15 assumes the session runs a shell (dch's default command) that reads input once it has
started: it is a smoke check of exit and close. A shell whose rc files discard type-ahead, or
stay silent past the step's 5 s, fails it falsely. 16 checks the same close without typing: a
0x02 create with `"command": ["/bin/sh", "-c", "exit 3"]`. 12, 14, 15 and 16 each start a new
session, so each needs `create` in `ops` (`requires_op`): a `dch serve` without `--allow-create`
refuses an attach to an unknown name (see [0x01 attach](#0x01-attach-0x02-create-and-the-attached-connection)),
and the runner skips all four there.

Not in the set: the 0x12 frame before 15's and 16's close (pty output of no fixed frame count
comes first, and `expect` takes the next frame, so the format cannot express it), and attach on
a watch connection (the frame between the snapshot and the 0x13 depends on a second op,
`sidekick`; since #838 an op list in `requires_op` and `unless_op` could split it into two
fixtures, not written yet). Prosper's unit tests pin both.

It exits 0 when every fixture that applies passes. Prosper's CI runs the same files against an
in-process server with fakes for dch (`RemoteFramesGoldenTests`), over plain TCP and over TLS; that test fails with a clear
message when `docs/protocol/golden` is not beside `app/`.

### Fixture format

One JSON object per file:

| Key | Meaning |
|-----|---------|
| `id` | Name for the report. |
| `about` | What it pins. |
| `requires_op` | Run only when the server's 0x08 `ops` lists it: one op, or an array of ops that must all be listed. |
| `unless_op` | Run only when the server's 0x08 `ops` does not list it (#838). |
| `mutating` | Changes server state: run only with `--mutating`. |
| `setup` | Hex frames, each sent on a fresh connection before the steps; one reply frame is read, then that connection closes (#838). A setup that gets no frame fails the fixture. |
| `cleanup` | Hex frames sent on a fresh connection after the fixture, pass or fail. |
| `steps` | In order, on one connection. |

A step is one of:
- `{"send": "<hex>"}`: these bytes, as one write. Whitespace in hex is ignored.
- `{"expect": <frame>}`: the next frame, whole within 5 s of the step's start, must match.
  The 5 s is armed again at every step, not once per connection (both runners; Prosper's
  tests pin it).
- `{"expect_one_of": [<frame>, ...]}`: as `expect`, and the frame must match one of them.
- `{"expect_close": true}`: the server closes the connection within 5 s of the step's start
  (EOF or reset). Bytes that arrive before the close are ignored, but do not extend the 5 s:
  a session that keeps drawing and never closes fails the step.
- `{"expect_quiet": <seconds>}`: for that long, no frame other than 0x10 arrives and the
  connection stays open (0x10 is pty output, which may come at any time on an attached
  connection). Pins "no reply".

A `<frame>` is `{"type": "<hex byte>"}` plus at most one of:
- `"json": <shape>`: the payload is JSON matching the shape;
- `"payload": "<hex>"`: the payload is exactly these bytes (`""` is empty);
- `"nonempty": true`: the payload has at least one byte.

Every frame received must also be within the 8 MiB send limit.

### Shapes

A shape matches by keys and types; values are fixed only where they are deterministic.

- `"string"`, `"int"`, `"number"`, `"bool"`, `"object"`, `"array"`, `"any"`. `int` is a JSON
  number with no fraction (not a bool); `number` is any JSON number.
- `"string~<regex>"`: a string the regex matches in full, to the last character: a trailing
  newline the regex does not match fails (Python's `re.fullmatch`).
- `{"key": shape, "?opt": shape}`: an object with every plain key, each `?`-prefixed key
  optional; other keys are allowed (a minor version may add them).
- `[shape]`: an array whose every element matches; `[]`: any array.

## Known gaps and open questions

Where Prosper's server, the phone and this spec do not yet line up. Nothing here changes the
rules above; each item is either a known limit of the code or a decision still open.

### Known gaps

- **M1. No general send limit.** Prosper checks the 8 MiB limit only on libraryResp and the
  clipboard frames, and on listResp in part: past 1 MiB, the smaller of its two readers (a dch
  client drops the host past RF_LIST_MAX, v1.99.0 rframe.h:26, rframe.c:189; the phone reads up to
  8 MiB), its rows lose `harness`, the largest encoded title first, until the frame fits (#1136; a
  title is never cut, so the phone splits it as the Mac does). A list still over 1 MiB without any
  title goes out as it is. historyResp (thousands of pinned records), snapshotResp, commandsResp,
  modelsResp and chatDelta are sent unchecked; one over 8 MiB makes the phone drop the connection.
- **M2. Prosper refuses no client version.** The phone states `{"proto": "1.0"}` in 0x08 and
  `dch serve` refuses a newer major (Q1), but Prosper ignores the payload, so a newer-major
  client is answered as a 1.0 one.
- **M3. `create` advertising** (resolved, #800). Prosper lists `create` since #800; an older
  Prosper serves 0x02 without listing it, which the client rule in
  [`ops`](#ops-what-a-client-may-send) covers (`server` `"prosper"` or absent allows it).
- **M4. 0x0a's gate** (resolved, #800). 0x0a is gated on `paste_image`, which Prosper lists
  since #800, or a Prosper server (an older one lists nothing). A dch host without 0x0a lists
  no `paste_image`, so the phone hides its paste-image key there. 0x07 and 0x09 stay base
  frames in the core subset.
- **M5. kill and rename never report failure.** 0x04 and 0x06 answer an empty 0x14 even for a
  malformed request or an unknown session; only a name starting with `-` gets 0x13 (kill on
  both servers, rename on `dch serve` only). Kept in 1.0 for `dch serve` (Q2); Prosper's rename
  answers 0x13 when `dch -m` fails (#811) or when it runs none for a name `name_ok` refuses (#879),
  so fixture 08 accepts either.
- **M6. The watch stream's sidekick frame.** Prosper sends `0x14 {"sidekick"}` on every stream
  (it always lists `sidekick`). This spec makes it conditional on `sidekick` in `ops`, so a dch
  server need not invent one. Since #1756 the same frame also carries `"groups"` (what 0x2f
  answers); a phone sends 0x2f only when `groups` is in `ops`, else 0x2d.
- **M7. Any tailnet peer is trusted** (resolved, #777). Prosper checked only the peer's
  address, so every device on the tailnet, nodes shared into it included, could connect. Since
  #777 it runs the owner check on every connection; see
  [Decided defaults](#decided-defaults-for-dch-serve).
- **M8. `hostname` is not a DNS name on Prosper.** It carries the computer name, the same value as
  `name`. A dch server sends `gethostname()`.
- **M9. Replies can trail.** Prosper's 0x08 reply waits up to 0.25 s for a dch version probe,
  0x09 on an attached connection forks `dch --read`, and every `ops`-gated request runs off the
  connection, so a request pipelined behind one of these can be answered first. See
  [Connections](#connections).
- **M10. The bind trusts the whole 100.64.0.0/10 range.** Prosper binds the first IPv4 address
  in 100.64.0.0/10 on any interface and accepts any peer in that range. Other VPNs use the same
  CGNAT range (Cloudflare WARP's 100.96.0.0/12, NordVPN Meshnet). With one of them up, Prosper
  may bind that interface instead of Tailscale's and trust that network's peers. Prosper does
  not tell Tailscale's interface apart today.
- **M11. 0x0a answers 0x14 for bytes that are not an image.** Prosper sets the pasteboard only
  when it can read the bytes as an image, but answers an empty 0x14 either way, so a client
  cannot tell a paste that did nothing.

### Decided defaults for `dch serve`

Answers already given to the dch team, and dch's own answers to what was asked of it (the
former Q11-Q15). They are the defaults `dch serve` builds to; where Prosper differs today, the
gap above or the item says so.

- **Bind address.** `dch serve` binds one IPv4 address, port 8771:
  - by default the host's Tailscale IPv4: the first line of `tailscale ip -4` when the
    `tailscale` CLI is on `PATH`. When the CLI is on `PATH` but fails, times out or prints
    nothing (tailscaled stopped, logged out, NeedsLogin), it refuses to start ("tailscale
    reported no address"), with no fallback: an ISP's CGNAT address is in 100.64.0.0/10 too
    (dch, was Q11);
  - only when the CLI is not on `PATH`: the first IPv4 address in 100.64.0.0/10 on any
    interface, as Prosper finds it (which carries [M10](#known-gaps) over);
  - `--bind <ipv4>` overrides it and relaxes nothing: the 100.64.0.0/10 peer gate and the owner
    check still apply, so a non-tailnet bind admits nobody, and `dch serve` says so in a
    startup warning. A wildcard (`0.0.0.0`) or any other non-unicast address is refused at
    startup. A test-only loopback bypass (an explicit environment variable plus a loopback
    bind) exists for dch's CI (dch, was Q13);
  - with no address found and no `--bind`, it refuses to start (Prosper instead retries with
    backoff; the phone sees no difference: nothing listens either way);
  - when the bind fails (any error), it exits non-zero with a clear message; EADDRINUSE names
    Prosper or another `dch serve` as the likely holder. No retry loop: the service manager
    restarts it (systemd `After=`/`Wants=tailscaled.service`, `Restart=on-failure`,
    `RestartSec=5`; launchd `KeepAlive`) (dch, was Q12);
  - when `<tailscale ip>:8771` is taken (Prosper serves that Mac, say), it refuses to start;
    there is no alternate port in 1.0. Prosper, finding the port taken (by `dch serve`, say),
    keeps retrying and says so in Remote Terminal's settings ("Port 8771 on your Tailscale
    address is in use (dch serve?)"). *Pending operator confirmation*; dch agrees
    ([Q10](#open-questions)).
- Accept peers only from 100.64.0.0/10. No IPv6 in 1.0.
- **A refused peer gets no frame.** Every refusal (the address, the owner check, a tagged
  peer, whois unavailable) is decided right after accept, before a byte is read, and the
  server closes the connection: no frame is read or sent. Prosper does this for every one of
  them (`DchSessionServer.accept`: a peer `allowPeer` refuses is cancelled at once; any other
  connection is not started until the owner check answers, and is cancelled when it refuses).
  The client's connect succeeds, then it sees EOF or a reset, and a request it already sent
  gets no reply. A client cannot tell this from a dropped link.
- **The owner check** (#777) compares the peer's whois `UserProfile.ID` with the host's
  `Self.UserID`, not login names. Trust is per node: every process on an owner's device, other
  local users on an owner's Mac included, and every LAN host behind an owner's subnet router
  gets in; `dch serve` is the same. Prosper (`DchOwnerCheck`) and `dch serve` (v1.33.1) share
  these rules:
  - ask the `tailscale` CLI: `tailscale status --json --peers=false` for the host,
    `tailscale whois --json <ip>` for the peer;
  - refuse this host's own addresses (any local user or app can connect from them, and whois
    would name the host's owner) with no whois, and the host's own node when whois names it.
    Loopback is left to the address gate;
  - treat a node as tagged when it has `Tags` or its user is `tagged-devices`;
  - refuse a peer whois does not know, and one whois fails for (or answers unreadably) while
    `tailscale status` works: Tailscale is answering and cannot vouch for it;
  - refuse a whois answer with no `Node`. Once the host's node id is known, Prosper and dch
    v1.33.1 also refuse a `Node` with no `StableID` (v1.33.0 needs a numeric `Node.ID`);
  - grant owner only while the host's `Self.UserID` is 0 or more: a negative host id has no
    owner, so every peer is refused, one whois names with the same negative id included (#855;
    `dch serve` `self_uid >= 0 && uid == self_uid`, and the dch 1.46.1 client's `*me < 0`).
    A negative peer id can then never match. Prosper's status line reads "Tailscale gives this
    Mac no valid user id (-1)";
  - remember a refusal Tailscale answered for 30 s, asking nothing for that address meanwhile.

  Where they differ:
  - **The host's own node.** Prosper matches status `Self.ID` with whois `Node.StableID`, as
    strings. `dch serve` v1.33.0 parses both `Self.ID` and whois `Node.ID` as digits, which only
    some self-hosted control servers give (on tailscale.com `Self.ID` is a `n...CNTRL` string); since
    v1.33.1 (dch #088) it compares `StableID` strings like Prosper.
  - **The host's state.** Prosper reads the host from `tailscale status` on every decision and
    requires `BackendState` `Running`; a host that answers anything else (`Starting` after
    wake, `NeedsLogin`, `Stopped`) is refused as answering, never relaxed, and not remembered,
    so the next connection asks again. `dch serve` reads the host owner once at startup and
    checks no `BackendState`.
  - **Which CLI.** Prosper tries `/Applications/Tailscale.app/Contents/MacOS/Tailscale` (the App
    Store and standalone apps), `/opt/homebrew/bin/tailscale`, `/usr/local/bin/tailscale`
    (Homebrew's tailscaled) and `/opt/local/bin/tailscale` (MacPorts) in that order, and uses
    the first whose status answers `Running`: an installed app with its daemon off hands over
    to a running Homebrew tailscaled. `dch serve` uses the first `tailscale` on its `PATH` (then
    `/usr/bin`, `/usr/local/bin`, `/opt/homebrew/bin`), else the app's, whether or not it answers.
  - **The bound.** Prosper bounds each decision at 2 s. A timeout before `tailscale status`
    answered counts as not answering; one after it (whois hung) is refused as answering. Prosper
    does not remember a timeout.
  - **Repeats.** Prosper also remembers an allowed owner's device for 30 s, and connections
    from an address whose check is in flight wait for that check (one whois per phone burst of
    handshake, watch and attach); `dch serve` asks again per connection.

  Prosper logs one line per cause (not per connection) and shows the last refusal in Remote
  Terminal's settings ("Couldn't verify 100.64.0.1: Tailscale isn't answering. Turning on
  "Allow when Tailscale isn't answering" would let it in."), cleared when an owner's device next
  connects. `dch serve --check-peer <ip>` prints the decision for one address; Prosper has no
  such dry run.
- **A tagged host**, *pending operator confirmation*. No user owns a tagged host: its
  `Self.UserID` is the tagged-devices identity. Prosper has no `--allow-user`: on a tagged host
  it refuses every peer, with "this Mac is a tagged Tailscale device, so no user owns it" in its
  settings. `dch serve` refuses to start there unless given
  `--allow-user <login or numeric user id>`, repeatable. It then accepts only peers whose
  whois user is one of those: a number is compared exactly with `UserProfile.ID`, a login with
  `UserProfile.LoginName`, ASCII case-insensitively. The docs recommend ids (dch, was Q15).
- **`--allow-user` on an untagged host** is refused at startup ("--allow-user is only for
  tagged hosts; an untagged host serves its owner") (dch, was Q14).
- **Tagged peers** are refused, with no flag to allow one in 1.0. *Pending operator
  confirmation*; dch agrees ([Q9](#open-questions)).
- **Whois unavailable** (tailscaled down or its LocalAPI unreachable), *pending operator
  confirmation*: fail closed by default, so the peer is refused as above and `dch serve` logs a
  line. `--whois-optional` relaxes only Tailscale not answering (whois and status both fail):
  that peer is accepted and a warning is logged. It never relaxes a whois failure while status
  works, nor startup: `dch serve` always needs the host owner (`Self.UserID`) when it starts,
  and refuses to start without it. Prosper's equivalent is the setting "Allow when Tailscale
  isn't answering" (off by default; key `remoteAllowWhenTailscaleDown`): it covers no CLI
  installed, every CLI failing to start or to reach tailscaled, and the 2 s bound passing
  before `tailscale status` answered. While it is on and Tailscale isn't answering, any peer
  that passed the address gate gets in unverified, another user's or a tagged one included.
  Prosper has no startup check: it asks for the host owner per decision, so the same setting
  covers it.

### Open questions

| Id | Question | Asked of |
|----|----------|----------|
| Q1 | Should clients send `{"proto": "1.0"}` in the 0x08 request, so a server can refuse a newer major with 0x13 (Prosper ignores the payload today, so this is compatible)? (M2) **Answered: yes.** `dch serve` accepts `{"proto": "1.0"}` and answers 0x13 to a newer major; the phone sends `{"proto": "1.0"}` since TestFlight build 162; see [Versioning](#versioning). | dch, prosper-ios |
| Q2 | Should `dch serve` keep kill and rename's empty 0x14, or answer 0x13 on failure (fixtures 07 and 08 would then allow either)? (M5) **Answered: keep the empty 0x14** in 1.0 (0x13 only for a name starting with `-`); see [0x04 kill, 0x06 rename](#0x04-kill-0x06-rename). | dch |
| Q3 | Should Prosper list `create` in `ops`, so the phone gates 0x02 the same way on every server? (M3) **Answered: yes** (#800); see [`ops`](#ops-what-a-client-may-send). | Prosper, prosper-ios |
| Q4 | May `dch serve` answer 0x09 with an empty 0x19 when it has no screen read to offer? **Answered:** it answers from dch's VT mirror (as `dch --read --ansi`) with the caret appended; an empty 0x19 only when it has no screen to offer (for example no mirror in a lite build, or a connection that has not attached; Prosper also for an attached nameless create or a failed `dch --read`); never 0x13 (a frame-too-large 0x13 aside). See [0x01 attach, 0x02 create](#0x01-attach-0x02-create-and-the-attached-connection). | dch |
| Q5 | The phone ignores `proto` today. It should refuse a host whose major is above 1. **Answered:** it does since TestFlight build 162; see [Versioning](#versioning). | prosper-ios |
| Q6 | Gate the phone's paste-image (0x0a) on an op, since a dch host has no Mac clipboard? (M4) **Resolved** (#800): on `paste_image`, or a Prosper server; see [`ops`](#ops-what-a-client-may-send). | prosper-ios |
| Q7 | Gate "new session" on `create` for `server: "dch"` until Q3 is settled? (M3) **Resolved** (#800): on `create`, or a Prosper server; see [`ops`](#ops-what-a-client-may-send). | prosper-ios |
| Q8 | The phone's 0x2e client is not on its main branch yet: confirm it sends `{"device_id"}`. **Answered: yes** (prosper-ios confirmed); see [0x2e watch](#0x2e-watch-gate-watch). | prosper-ios |
| Q9 | How does a `dch serve` operator allow a tagged peer node (a flag naming tags, or none in 1.0)? Working default, *pending operator confirmation*: tagged peers are refused in 1.0, no flag; dch agrees. | dch, operator |
| Q10 | Prosper and `dch serve` on the same Mac both want `<tailscale ip>:8771`; the second bind fails. Should `dch serve` take another port there, and how would the phone find it? Working default, *pending operator confirmation*: `dch serve` refuses to start when `<tailscale ip>:8771` is taken ("Prosper already serves this Mac"); no alternate port in 1.0; dch agrees. | dch, prosper-ios |
