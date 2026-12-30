# Session backend interface, interface 1.0 (#2489)

This is the contract between **Prosper** and the **session backend** that holds its terminal sessions: today
always `dch`. It is written from what Prosper's code does at v2.191.0-beta.3 (c2d70d46), so a third-party
multiplexer (cmux, rex, herdr, ...) can be put behind Prosper by a dch shim that speaks it. Step 2 ruled it
([Rulings](#rulings)); step 3 is a Swift protocol with dch as its first adapter and no behaviour change (3a, #2494:
the core verbs and the Settings "dch shim" path), step 4 a conformance kit a shim can run (see [Step 3 plan](#step-3-plan)).

This is a different layer from [remote-frames](protocol/remote-frames.md). There Prosper is a *server* for the
iPhone app on TCP 8771; under it Prosper runs dch for every frame. This document is that "runs dch" layer, which
the Mac's own Agent Island, Agents window, X-ray, Text Viewer editor and control verbs share with the phone.

Every claim carries `file:line` into `app/Sources/ProsperApp` at c2d70d46. [Appendix A](#appendix-a-inventory)
is the full inventory; [Appendix B](#appendix-b-exit-codes-and-error-text-prosper-reads) the exit codes and
error text Prosper parses; [Appendix C](#appendix-c-version-gates) every version gate.

## Contents

- [What Prosper actually speaks today](#what-prosper-actually-speaks-today)
- [Transport](#transport)
- [Terms](#terms)
- [Handshake and versioning](#handshake-and-versioning)
- [Required verbs](#required-verbs)
- [Optional verbs](#optional-verbs)
- [Side channels](#side-channels)
- [Timing Prosper relies on](#timing-prosper-relies-on)
- [Writing a dch shim](#writing-a-dch-shim)
- [Checking your shim](#checking-your-shim)
- [How Prosper finds dch](#how-prosper-finds-dch)
- [Step 3 plan](#step-3-plan)
- [Rulings](#rulings)
- Appendices: [A inventory](#appendix-a-inventory), [B exit codes and text](#appendix-b-exit-codes-and-error-text-prosper-reads), [C version gates](#appendix-c-version-gates)

## What Prosper actually speaks today

- **Prosper never speaks dch's master socket protocol.** Every operation is an exec of the dch binary with an
  argv (never through a shell), its environment set by Prosper, and its stdout (JSON array, JSON lines, raw screen
  bytes or plain lines), stderr and exit status read back (`DchCommand.runCapturingBoth`,
  `Server/DchCommand.swift:624`).
- **Attach is a dch client on a pty Prosper owns.** Prosper opens the pty, sets its size with `TIOCSWINSZ`
  (`Server/PtyChild.swift:173`), writes the user's bytes to it and reads the screen bytes from it. The client
  talks to its master however it likes; Prosper never sees that hop (`Server/DchSessionServer.swift:1-12`,
  `AgentWindow/AgentTerminal.swift:42-66`).
- **Five side channels bypass the CLI** (see [Side channels](#side-channels)): stats of the socket dir, a
  connect-only liveness test of `<name>.sock`, dch's per-session record files, dch's config file, and a `ps`
  scan for orphaned clients. A dch shim needs none of them: `list` answers for it ([Q5](#rulings)).
- **No capability list exists.** Prosper learns what the backend can do from `dch --version` (exactly
  `dch X.Y.Z`) and each master's `version` in `--ls-json`, against 33 per-feature minimums (Appendix C).
- **Not used:** dch's `--perf-log` (no reference in `app/`; Prosper's `Perf` spans are its own), any dch
  clipboard verb (OSC 52 arrives in the attach byte stream, `AgentWindow/AgentTerminal.swift:1065-1072`;
  `Server/DchClipboard.swift` is the phone's clipboard sync, not a dch call), and `dch serve` (Prosper refuses
  `serve` as a ctl word, `Server/DchCtl.swift:378`).

## Transport

**A dch shim speaks interface 1.0's uniform form; dch keeps its own argv.** Both are a program run with an argv
(never a shell), its stdout and exit status read back, plus a client on a pty Prosper owns for attach. Prosper
picks one by the Settings field "dch shim" (Agent Sessions, [Q1](#rulings)): empty is the bundled dch and its
argv exactly as today; a set path is a dch shim and gets the uniform form below. The `dch today` line under each
verb is the argv dch gets; a shim never sees it.

- **Uniform form.** `<shim> <verb> [NAME] [flags] [-- ARGV...]`: one lower-case verb word first, the session name
  second, flags after, and `--` before any words that belong to the program or the user (after `--` every word is
  literal). Every verb prints **one JSON value** on stdout and exits 0 (`SessionBackend/SessionBackend.swift`,
  `DchShimBackend`). Unknown keys are ignored; missing optional keys take a default.
- **Errors.** Exit 1 and one object on stdout, `{"error": {"code": "...", "message": "..."}}`. `code` is one of a
  fixed list; anything else is read as `failed`. `message` is one line for a person (Prosper shows at most 300
  characters of it, for rename).

  | code | meaning | what Prosper does |
  |---|---|---|
  | `no_session` | no session of that name in the namespace | kill: "no such session"; rename: "no such session" |
  | `bad_name` | the name breaks the backend's own rule | shows the message |
  | `name_taken` | create of a name that exists | shows the message |
  | `no_mirror` | read: this session keeps no screen | never auto-answers its prompts |
  | `not_reading` | send: the program is not reading input | the text counts as not delivered |
  | `unsupported` | a verb or flag this shim does not have | the feature stays off |
  | `failed` | anything else | shows the message |

- **Environment.** Prosper sets `DCH_SOCKET_DIR` on every call: the *namespace* (below), whatever the backend
  stores there. It removes `DCH_SESSION`, sets `TERM=xterm-256color` and `COLORTERM=truecolor` (when unset) for
  attach, and adds the user's login `PATH` for create (`AgentIsland/AgentIslandCommands.swift:7-13`,
  `Server/DchCommand.swift:265-281`, `AgentIsland/AgentIslandActions.swift:1746-1752`). A pty attach from the phone
  gets `DCH_SOCKET_DIR` only while Remote Terminal isolates its sessions; without it, the shim's default namespace.
- **stdin.** Closed (`/dev/null`) for every core verb.
- **Bounds.** A call Prosper's bound cuts off gets SIGKILL to its own pid and counts as "no answer", never as a
  failure (`DchCommand.bounded`, `Server/DchCommand.swift:717`); see [Timing](#timing-prosper-relies-on).
- **dch today.** dch's own CLI: verbs with `--json` print one JSON value or JSON lines, non-zero exits with a
  meaning are in Appendix B, and secret text for X-ray is read from stdin (`-` in argv, at most `PIPE_BUF` bytes;
  `Server/DchCtl.swift:164-185`, `Server/DchCommand.swift:622-632`).

## Terms

- **Namespace (`dir`).** A socket directory. Prosper lists several at once (the default, an isolated one at
  `~/.config/prosper/dch-isolated`, `Server/DchCommand.swift:388`) and keys every session by
  `(dir, name)` (`AgentSessionKey`). A backend must keep two namespaces' sessions apart when called with two
  values of `DCH_SOCKET_DIR`. dch's default rule: `$DCH_SOCKET_DIR`, else `$XDG_RUNTIME_DIR/dch-$UID`, else
  `/tmp/dch-$UID` (`Server/DchCommand.swift:403-407`). A dch shim may treat the value as an opaque key.
- **Session name.** At most 255 bytes, non-empty, no leading `-`, no `/`, no control or bidi code points, not
  `serve` (`Server/DchCtl.swift:193-200`). Names are compared case-folded (`AgentIsland/AgentIslandActions.swift:445-448`).
  `host:name` means a session on another host (dch's remote verbs only; a dch shim never gets one).
- **Alias.** A display name set by rename; empty clears it.
- **Master version.** A running session's own backend version string, which may differ from the binary's.
- **Record.** What the backend remembers about a session after it ended (history, revive, pin, forget).
- **Agent state.** `working`, `idle`, `blocked`, `done` or empty (unknown), derived by the backend from the
  session's screen (`Server/DchCommand.swift:307`). Prosper's island is built on it.

## Handshake and versioning

**A dch shim ([Q3](#rulings)):** `info` is the first call, once per path and file mtime, bounded at 4 s and never
on the main thread (`SessionBackends.backend(at:)`):

```
<shim> info
{"interface": "1.0", "name": "rex-shim", "version": "0.4.0",
 "verbs": ["list", "attach", "create", "kill", "rename", "read", "send", "keys", "status", "say", "list-follow"],
 "compat_dch": "1.225.0", "config_keys": ["group", "group_color"]}
```

- `interface` is `"<major>.<minor>"` (one to four digits each), as remote-frames' `proto`: a minor adds optional
  verbs and keys, a major breaks. A newer major is refused and the bundled dch is used.
- `verbs` turns optional verbs on; one not listed is never run. A shim that does not answer `info` (no JSON,
  non-zero exit, a timeout) keeps the [required verbs](#required-verbs) only, and is asked again after a minute.
  When it then answers, Prosper sends the `config-set` values it had skipped and reads `history` again.
- `compat_dch` (optional, `X.Y.Z`): the shim also forwards dch's raw argv at that dch version. Only then does the
  phone get its raw ctl ([Q4](#rulings)).
- `config_keys` (optional, an array like `verbs`; absent: none): the `config-set` keys the shim acts on, of
  `auto_allow`, `sidekick_pattern`, `group`, `group_color`. Prosper sends only those, and only with `config-set` in
  `verbs`. Listing `auto_allow` says the shim answers permission prompts itself while it is true; only then does
  Prosper's island stand down. Without it Prosper answers prompts itself, `config-set` or not.

**dch** is the empty setting and is never asked `info`. Its verbs come from `dch --version` (exactly
`dch X.Y.Z`; `Server/DchCommand.swift:147-163`, probed once per path and mtime, bounded at 4 s) through Appendix C.
Each `--ls-json` row's `version` is its master's; a control verb runs only when the binary is at least the verb's
minimum and every live master's version (`DchCommand.gate`, `Server/DchCommand.swift:188`).

## Required verbs

Every dch shim answers these. Inputs follow the [uniform form](#transport); `NAME` is a session name in the
namespace given by `DCH_SOCKET_DIR`.

### list

- **Shim:** `list` prints one JSON array, one object per live session.
- **dch today:** `--ls-json`, else the legacy `-lj` (`name\talias\tepoch` lines) when that prints nothing
  (`Server/DchCommand.swift:292-295`, `AgentIsland/AgentIslandModel.swift:733-738`).
- **Row keys.** Required: `name` (string), `activity_epoch` (int, seconds since 1970 of the last output), `state`
  (agent state). Optional keys Prosper reads: `alias`, `harness`, `version`, `cwd`, `cols`, `rows`, `clients`,
  `agent`, `agents`, `subagents`, `shells`, `viewing`, `meta`, `meta_epoch`, `auto_allowed`, `claude_session_id`,
  `transcript_path`, `claude_foreground`, `group`, `group_manual`, `questions`, `schedules`,
  `block`, `relaunch`, `prompt`, `state_reason`, `program_status` (parsers:
  `Server/DchCommand.swift:307-331`, `AgentWindow/AgentWindowModel.swift:10-67`). Bounds: `harness` at most
  24573 bytes, `agents` at most 9999, `cols`/`rows` 1-65535.
- **Also answers:** for a dch shim, liveness (list membership) and activity (`activity_epoch`, keep-awake included;
  [Q5](#rulings)). An empty array is "no sessions"; an error or no answer keeps the previous rows.
- **Timing:** well under 4 s; called at most every 2 s per namespace while the island polls
  (`AgentIsland/AgentIslandPoller.swift:83`).

### attach

- **Shim:** `attach NAME [--force] [--create [--cwd DIR] -- ARGV...]`, a client on a pty Prosper opens. Plain:
  attach only, never create (the Agents window). With `--create`: create the session running ARGV (empty: the
  shim's default shell) when it is missing, else attach (the phone, the Text Viewer editor). `--force` takes the
  session over from its other clients (the phone's attach frame). `--force` comes before `--create`: after `--`
  every word is the program's.
- **dch today:** `-E -a NAME` (window, `AgentWindow/AgentTerminal.swift:42-48`), `-E [-f] -n NAME [-- ARGV]`
  (phone and editor, `Server/DchCommand.swift:243-270`), `--scrollback N` appended for dch 1.40.0+.
- **Pty contract.** Bytes Prosper writes to the pty are the user's input, raw; bytes the client writes are the
  screen: VT/xterm with 24-bit colour, OSC 8 links and OSC 52 clipboard passed through. A resize is the pty's
  `TIOCSWINSZ` and the SIGWINCH it raises; the last active client to report sets the session's size. No in-band
  detach key: Prosper detaches by closing the pty or killing the client.
- **End:** the client exits. Exit 0 with the session still live is a detach, anything else is "the session ended"
  (`Server/DchCommand.swift:480-510`; a dch shim's liveness is its `list`).
- **Must be fast:** first screen bytes within a frame or two.

### create

- **Shim:** `create NAME [--group G] [--cwd DIR] -- ARGV...`, detached; prints `{}` (any object) on success, an
  error otherwise (`name_taken`, `bad_name`, `failed`). Prosper runs it in DIR as its working directory too.
- **dch today:** `--spawn NAME [--group G] -- ARGV...` run in the folder (`AgentIsland/AgentIslandActions.swift:1674-1677`);
  a refusal's last stderr line `dch: NAME: <why>` is shown.
- **Env:** the session's own variables are in the call's environment (`AgentPool/AgentPoolSessionEnv.swift:23-26`).

### kill

- **Shim:** `kill NAME` prints `{}`; `no_session` when there is none.
- **dch today:** `-k NAME` (`killed: NAME`, exit 0; else `no session: NAME`, exit 1;
  `AgentIsland/AgentIslandActions.swift:1138-1150`, `Server/DchCommand.swift:513-516`).
- **Rule:** never kill more than the named session (Prosper never passes an empty or flag-shaped name).

### rename

- **Shim:** `rename NAME -- ALIAS` (empty ALIAS clears; after `--`, so an alias such as `--force` is never read as a
  flag) prints `{}`; an error's message is shown to the user.
- **dch today:** `-m NAME ALIAS`; stderr `no session: NAME` and `dch: name looks like a session_id` are mapped to
  Prosper's words (`Server/DchCommand.swift:520-548`).

### read

- **Shim:** `read NAME [--ansi]` prints `{"screen": TEXT, "cursor": {"row": R, "col": C}}`: the rendered screen
  (plain, or with SGR colour for `--ansi`) and the caret, 1-based (optional). `no_mirror` when the session keeps
  no screen.
- **dch today:** `--read NAME [--ansi] [--cursor]`, the screen on stdout, `cursor ROW COL VISIBLE WRAP` on stderr,
  exit 3 for no mirror (`Server/DchCommand.swift:354-370`, `AgentIsland/AgentIslandController.swift:3023`,
  `Control/ControlSessionsRead.swift:18`).
- **Timing:** under 4 s; the island reads a blocked session's screen again 2 s after answering.

### send and keys

- **Shim:** `send NAME -- TEXT` (literal text, no Enter) and `keys NAME KEY...` (named keys: `enter`, `escape`,
  `up`, `down`, ...), each printing `{}`. `send` answers `not_reading` when the program is not reading: Prosper
  counts that as not delivered; a timeout counts as delivered.
- **dch today:** `--send NAME -- TEXT` (exit 1 with `input dropped` = not reading) and `--keys NAME KEY...`
  (`AgentIsland/AgentIslandController.swift:3018-3026`).

## Optional verbs

Prosper hides the feature when the backend does not offer the verb: for a dch shim, when `info`'s `verbs` lacks
it; for dch, when its version is below the gate. Interface 1.0 defines the shim form of three:

- `status NAME` prints `{"state": "working"|"idle"|"blocked"|"done"|""}` (dch today: `--status NAME`, one word).
- `say NAME -- TEXT` pastes TEXT as one message and presses Enter once it shows; one JSON object (dch today:
  `--say NAME --json -- TEXT`). Bounded at 70 s.
- `list --follow` prints `list`'s array again, one line per change (dch today: `--ls-json --follow`). Declared as
  `list-follow`; a 3a Prosper still polls `list` for a shim.

3b (#2495) defines the shim form of the action, history and config verbs below (`### Actions, history and config`).
3c (#2496) defines X-ray's (`### X-ray`). The table is dch's argv today. Each row's file:line is in Appendix A.

| Verb | Call | Out | Feature hidden without it |
|---|---|---|---|
| status | `--status NAME` | one agent-state word | island prompt answering falls back to screen parsing only |
| list-follow | `--ls-json --follow` | one `--ls-json` array per line, a line per change | island polls `list` every 2 s; exit 2 = unsupported (`AgentIsland/AgentIslandPoller.swift:338`) |
| say | `--say NAME --json -- TEXT` | one JSON line | "Message" and the phone's say: falls back to send + keys |
| run | `--run NAME -- TEXT` | text | phone ctl only |
| detach | `-d NAME` | text | phone ctl only |
| passive / active | `--passive\|--active NAME --pid PID` | exit 0 | kept panes detach on switch instead of staying passive |
| scrollback | `--scrollback N` after attach argv | history rows before the screen | new panes start at the visible screen |
| history | `--history --json` | array of records | History tab, Resume |
| revive | `--revive (NAME\|FILE.json\|--all) [--as NEW] [--no-message] [--env K=V] [--unset K] --json` | action lines | Resume, Resume interrupted |
| pin, unpin, forget | `--pin\|--unpin\|--forget NAME... --json`, `--forget --all --json` | action lines | History edit |
| stop | `--stop NAME... --json` | action lines | Stop |
| restart | `--restart (NAME\|--all) --include-agents [-f] --json` | action lines | Restart, Restart stale agents |
| stop-shell | `--stop-shell NAME ID --json` | `{"name","id","result","reason"}` | a shell row's Stop |
| view-agent | `--view-agent NAME ID\|main --json` | one JSON line | subagent view switch |
| groups | `--group-set NAME (G\|--auto) --json`, `--group G` on spawn, `group = NAME = REGEX` config lines | action line | group tabs follow Prosper's own patterns only |
| auto-allow | `--build`, `--config`, `auto_allow`/`sidekick_pattern` config keys | text | Prosper's island stays the only prompt answerer |
| remote hosts | `--host H ...`, `--ls-json --remote [--follow]`, `--history --json --remote`, `H:NAME` | as local | remote sessions in the Agents window |
| xray | `--xray NAME FORM... --json` (below) | JSON | the X-ray panel (its Context and Activity bands), ⌘⇧X / ⌘⇧Z, recap, ref cards, the phone's X-ray |
| master move | `--restart NAME --json` with a newer binary | action lines | dch-only (#2378); not part of the interface |

### Actions, history and config (3b)

Each is offered only when `info`'s `verbs` lists it; otherwise its feature is hidden or refused with "not offered by
the dch shim" and nothing runs (Prosper never sends dch argv to a shim). Free text always follows `--`.

- `history [--remote]` prints an array of records with dch's `--history --json` keys (`name`, `alias`, `cwd`, `argv`,
  `started`, `updated`, `ended`, `end`, `agent`, `codex`, `pinned`), live sessions' records included. A shim record
  is addressed by its `name` only: Resume, pin, unpin and forget send NAME (a `file` key is ignored). Prosper
  never reads `$XDG_STATE_HOME/dch/sessions` for a shim. **dch today:** `--history --json [--remote]`.
- `revive NAME [--as NEW] [--no-message] [--env K=V]... [--unset K]...` (action lines). No `--all` and no record
  file: "Resume interrupted" is hidden. **dch today:** `--revive (NAME|FILE.json|--all) ... --json`.
- `stop NAME...`, `restart NAME... [--include-agents] [--force]` (action lines). Restart all restarts each live row by
  name (a group's Restart all only that group's rows); the phone's Restart `{"all":true}` is refused under a shim, as
  restart has no `--all` form. Stop is gated on `stop` alone (Restart on `restart`), and a row needs no master `version` for it. Rename
  (required) sends `rename NAME -- ALIAS` from the island, the window and the phone alike. **dch today:** `--stop NAME... --json`, `--restart (NAME|--all) --include-agents [-f] --json`.
- `pin NAME...`, `unpin NAME...`, `forget NAME...|--all` (action lines; History edit needs all three).
  **dch today:** `--pin|--unpin|--forget NAME... --json`, `--forget --all --json`.
- `group-set NAME (G|--auto)` (one action line). **dch today:** `--group-set NAME (G|--auto) --json`.
- `stop-shell NAME ID` prints `{"name","id","result":"ok"|"failed","reason"}`. **dch today:** `--stop-shell NAME ID --json`.
- `view-agent NAME (ID|main)` prints `{"name","result":"switched"|"already_main"|"refused","reason","detail"}`.
  **dch today:** `--view-agent NAME ID|main --json`.
- `passive NAME --pid PID` / `active NAME --pid PID` print `{}` (both must be listed). **dch today:** `--passive|--active NAME --pid PID`.
- `config-set KEY -- VALUE...` prints `{}`; KEY is `auto_allow` (`true`|`false`), `sidekick_pattern` (one regex),
  `group` or `group_color` (every line's value in order; none clears). Prosper sends a KEY only when `info`'s
  `config_keys` lists it. Offering `config-set` does not mean the shim answers permission prompts: only a shim whose
  `config_keys` lists `auto_allow` does (when it is true), and only then does Prosper's island stand down, as it does
  for dch's own auto-allow. Settings says, per key the shim does not take, what stays Prosper's: prompts answered by
  Prosper (`auto_allow`), groups Prosper's own (`sidekick_pattern`, `group`, `group_color`).
  **dch today:** Prosper rewrites those lines of dch's config file (`AgentIsland/DchConfigWriter.swift`).

`kill` and `say` run through the same action runner as dch's `-k` and `--say`; an error object there reads as its
message.

### Action output

A dch shim's action verbs print these same lines (and its error object for a refusal). Every long control verb (`--spawn`, `--revive`, `--stop`, `--restart`, `--pin`, `--unpin`, `--forget`,
`--group-set`, `--say`) prints one JSON object per line (`DchJSONLine`, `AgentIsland/AgentIslandActions.swift:80-106`):

```
{"name": "api", "phase": "pausing"}                 // progress; phases: pausing queued exiting relaunching resuming starting ending
{"name": "api", "phase": "master", "result": "ok"}   // a master-only step (master move)
{"name": "api", "result": "ok", "as": "api-2", "session_id": "...", "agent": "claude"}
{"name": "api", "result": "failed", "reason": "pinned", "detail": "api: pinned, unpin it first"}
```

`result` is `ok`, `failed`, `interrupted` or `skipped`; a line without `phase` and with `result` is final for
that name. Output may stream: Prosper's bound on these verbs is an *idle* bound, reset by each chunk.

### X-ray (optional, 3c)

[Q2](#rulings): X-ray is the optional `xray` verb, with dch's JSON as its definition. A dch shim whose `info` lists
`xray` gets every X-ray call in one uniform form:

```
xray NAME [FORM ARGS...]          one JSON value on stdout (the follow form: a stream of JSON lines)
```

It is dch's own X-ray argv with `--xray` read as the verb and `--json` left out: Prosper builds dch's argv and
rewrites it (`DchShimBackend.xrayArgs`, `SessionBackend/SessionBackend.swift`). The words after a valued flag go as
they are (a search text may itself start with `-`; `-` alone means the text is on stdin, see Transport). A History
record is addressed by its NAME (as `history` addresses it in 3b), never by a `FILE.json` path. A form the shim does
not take answers the error object with `unsupported`; Prosper reads it as that one read refused.

Without `xray` in `verbs`, X-ray is off for the shim: no X-ray button (its tooltip says "X-ray is not offered by the
dch shim"), no Go menu item, ⌘⇧X and the band toggles do nothing, no recap or ref card, and the phone's handshake
leaves out its "xray" op (a phone `--xray` ctl is refused). Prosper never sends dch's argv to a shim and never runs dch
in its place. The phone's X-ray goes to the shim's `xray` verb too, with or without `compat_dch`.

**Forms** (each after `xray NAME`; **dch today:** the same after `--xray NAME`, with `--json`):

- (none): chapters (prompts and commands) as one object.
- `--tasks`, `--memory`, `--questions`, `--schedules`, `--prompts [--limit N]`, `--refs [--limit N]`.
- `--search TEXT [--scope project]`, `--chapter ANCHOR`, `--since EPOCH`.
- `--ref TEXT [--scope S] [--full] [--budget-ms N] [--no-github]`.
- `--answer QID - [--notify N]` (the answer text on stdin), `--clear`.
- `--follow [--tasks --memory] [--schedules]`: JSON lines until Prosper ends it (SIGTERM).

Prosper sends a form only when the bundled dch's version takes it (Appendix C): a shim answers the forms of the dch
it ships with. dch's warm request line (`--xray NAME --requests --json`) and local reader (`--xray --requests
--json`) are dch-only: with a shim every read is one `xray` call.

**JSON shapes**, by the Swift decoder that reads them (`app/Sources/ProsperApp/AgentWindow/`): chapters
`XrayChapters.swift` / `XrayPanel.swift` (`XrayPanelModel.parse`); `--tasks` and `--questions` `XrayTasks.swift`;
`--memory` `XrayMemory.swift`; `--schedules` `XraySchedules.swift`; `--prompts`, `--refs` `XrayRefs.swift`;
`--search` `XraySearch.swift`; `--ref` `XrayRefCard.swift`; `--since` `XrayRecap.swift`; `--answer`
`XrayAnswer.swift`; `--follow` `XrayFollow.swift`. They are frozen as golden files (step 4, #2497), one minimal sample per
form in `docs/protocol/golden/xray/` (`forms.json` names each form's file and argv); `SessionBackendConformanceTests`
decodes every one with these decoders, so a decoder change that stops reading the frozen shape fails CI. `--prompts`,
`--refs` and `--clear` have no golden: only the phone's raw ctl sends the first two, and Prosper reads no answer from
`--clear`. The chapters golden holds a prompt sent while a turn ran (dch #615): its chapter carries `response_from`,
the anchor of the chapter holding the turn's response; a shim that leaves it out gets "No response yet." on that
prompt's card (#2527).

**dch today:** `--xray NAME <form> --json`, read as one JSON object, except the follow form, a stream of JSON lines
(`AgentWindow/XrayPanel.swift:80-90`, `Server/DchCtl.swift:316-330`). A record target is `FILE.json` in place of
`NAME` (`AgentWindow/XrayPanel.swift:73-78`).

## Side channels

These are outside the CLI today. Each row says what a program posing as dch had to provide before interface 1.0, and what answers it for a dch shim.

| Channel | What Prosper does | file:line | Before interface 1.0 | A dch shim |
|---|---|---|---|---|
| Socket dir listing | readdir of each namespace, `*.sock` = a live session; dir mtime gates the readdir | `AgentIsland/AgentIslandPoller.swift:34-69`, `Server/DchCommand.swift:456-462` | create `<dir>/<name>.sock` per live session | `list` / `list-follow` only; the stat becomes a dch-adapter optimisation |
| Sidecar mtimes | `.sock.act` (last output), `.sock.state`, `.sock.alias`, `.sock.meta`, `.sock.ver` mtimes decide whether to re-list without a fork; `.sock.act` alone drives keep-awake | `AgentIsland/AgentIslandPoller.swift:8-18`, `Server/DchCommand.swift:423-447` | touch them, or accept a fork per tick and a Mac that sleeps under a busy remote session | `activity_epoch` from `list` |
| Liveness connect | `connect()` to `<dir>/<name>.sock`, live if nothing arrives in 100 ms | `Server/DchCommand.swift:495-510` | a listening Unix socket at that path | `list` membership |
| Client files | `<name>.sock.client.<pid>`: which local process holds the session (Jump to its terminal) | `AgentIsland/AgentIslandModel.swift:1023-1042` | optional; without it Jump says "not attached" | an optional `clients` list in `list` |
| Session records | `$XDG_STATE_HOME/dch/sessions/<slug>/<name>.json` (`~/.local/state` default; slug = dir with `/` as `-`), opened `O_NOFOLLOW`, owner-only, at most 1 MB; its `argv` is run on Restart | `AgentIsland/AgentIslandActions.swift:1523-1555` | write the same JSON, or Restart/Resume lose the live session's argv | `history` includes live records |
| Config file | `$DCH_CONFIG`, else `$XDG_CONFIG_HOME/dch/config`, else `~/.config/dch/config`; Prosper rewrites only `auto_allow`, `sidekick_pattern`, `group`, `group_color` lines, atomically | `AgentIsland/DchConfigWriter.swift:27-33`, `:259-290` | ignore it (features off) | an optional `config-set` verb |
| Orphan sweep | `ps -axo pid=,ppid=,tty=,command=`; SIGHUP then SIGKILL to a `ppid 1` process with a tty whose command has `dch` and `-E` and not `--master-of` | `Server/DchCommand.swift:206-240` | a client named so that this matches, or orphans keep a stale size | the adapter tracks its own client pids |
| Transcript | the agent's own JSONL at `transcript_path` from `list` (dch maps it, Prosper reads it) | `AgentWindow/AgentTranscriptModel.swift:488-500` | report `transcript_path` and `claude_session_id`, or the window stays terminal-first | unchanged: a path in `list` |

## Timing Prosper relies on

| What | Bound | Where |
|---|---|---|
| Island calls (`list`, `read`, `status`, `send`, `keys`, `--version`, `--build`, `--config`) | 4 s, then SIGKILL | `Server/DchCommand.swift:693-702` |
| Phone-driven calls (list, read, rename, kill) | 10 s | `Server/DchCommand.swift:587` |
| `say` | 70 s | `AgentIsland/AgentIslandController.swift:3057` |
| revive / spawn (idle) | 300 s | `AgentIsland/AgentIslandActions.swift:1838` |
| restart, stop (idle) | 900 s | `AgentIsland/AgentIslandActions.swift:1841` |
| any action, absolute | 3600 s | `AgentIsland/AgentIslandActions.swift:1847` |
| phone ctl, short / long verbs (`--say --stop --revive --run`) | 60 s / 660 s, SIGTERM then SIGKILL after 2 s / 660 s | `Server/DchCtl.swift:19-22`, `:77-81` |
| list poll | not more often than every 2 s per namespace | `AgentIsland/AgentIslandPoller.swift:83` |
| list-follow restart | 1 s doubling to 30 s | `AgentIsland/AgentIslandPoller.swift:163-164` |
| liveness | 100 ms | `Server/DchCommand.swift:510` |

A backend that is slower is not broken, but Prosper shows the previous answer (list keeps its last rows,
`AgentIsland/AgentIslandModel.swift:752-754`) or "didn't answer in time". `list` and `read` are on the island's
hot path and should answer in tens of milliseconds.

## Writing a dch shim

How to write one in an afternoon, a reference shim over tmux and verb maps for rex, herdr and cmux: [dch-shims.md](dch-shims.md).

A dch shim puts another terminal multiplexer (rex, herdr, cmux, ...) behind Prosper. It is one executable; the
user sets its path in Settings, Agent Sessions, "dch shim" (absolute, a regular executable owned by you or root,
not group- or world-writable; else Settings says why and the bundled dch stays in use).

**Minimal verb set.** `info`, `list`, `attach`, `create`, `kill`, `rename`, `read`, `send`, `keys`, each in the
uniform form `<shim> <verb> [NAME] [flags] [-- ARGV...]`, each printing one JSON value and exiting 0:

```
info                                         {"interface":"1.0","name":"herdr-shim","version":"0.1.0","verbs":[...]}
list                                         [{"name":"api","activity_epoch":1700000000,"state":"idle"}]
attach NAME [--force] [--create [--cwd DIR] -- ARGV...]    (a pty client, see below)
create NAME [--group G] [--cwd DIR] -- ARGV...             {}
kill NAME                                    {}
rename NAME -- ALIAS                         {}
read NAME [--ansi]                           {"screen":"...","cursor":{"row":1,"col":1}}
send NAME -- TEXT                            {}
keys NAME KEY...                             {}
```

The phone shows only the actions the shim offers: its handshake lists history, revive (and Resume with no message), restart, stop, pin (needs `pin` and `unpin`), and forget only for the verbs `info` names; `groups` (Prosper's own group list) stays.

On the Mac, each control follows its own verb: Kill (`kill`) and New session and New shell (`create`) are always on, Message needs `say`, Resume needs `revive`, Restart needs `restart` and Stop needs `stop`; a shim without `revive` keeps Kill and New session, Message when it offers `say`, and Restart and Stop when it offers theirs.

Optional: `status`, `say`, `list --follow` (declare `status`, `say`, `list-follow` in `info`'s `verbs`).

**Optional verbs (3b)** and the Prosper feature each switches on (forms in [Optional verbs](#actions-history-and-config-3b)):

```
history [--remote]                           History tab, the phone's history
revive NAME [--as NEW] [--no-message] [--env K=V]... [--unset K]...    Resume, Resume (no message)
stop NAME...                                 Stop, Stop all
restart NAME... [--include-agents] [--force] Restart agent, Restart stale agents
pin NAME... / unpin NAME... / forget NAME...|--all    History pin, remove, Clear unpinned
group-set NAME (G|--auto)                    Move to group
stop-shell NAME ID                           a shell row's Stop
view-agent NAME (ID|main)                    the X-ray subagent view switch
passive NAME --pid PID / active NAME --pid PID         kept panes stay attached, passive
config-set KEY -- VALUE...                   Always allow, group lines: only the keys `config_keys` lists
```

**Optional verb (3c):**

```
xray NAME [FORM ARGS...]                     X-ray: the panel, its bands, recap, ref cards, the phone's X-ray
```

Forms and JSON in [X-ray](#x-ray-optional-3c): dch's `--xray` argv without `--json`; a record by its NAME.

`config-set` goes with `info`'s `config_keys` (for example `"config_keys": ["auto_allow", "group"]`): list
`auto_allow` only when your shim answers permission prompts itself; without it Prosper's island answers them. Settings
says which keys stay Prosper's.
`DCH_SOCKET_DIR` names the namespace on every call.

**The error object.** Exit 1 with `{"error":{"code":"no_session","message":"no session api"}}` on stdout; `code`
is one of `no_session`, `bad_name`, `name_taken`, `no_mirror`, `not_reading`, `unsupported`, `failed`
([Transport](#transport)). An unknown verb or flag is `unsupported`.

**The pty attach contract.** `attach` runs on a pty Prosper opened: read the user's raw bytes from it, write the
session's screen to it (VT/xterm, 24-bit colour), follow `TIOCSWINSZ`/SIGWINCH, print no detach banner, and exit 0
when Prosper closes the pty while the session lives on. With `--create`, start the session first when it is
missing. Nothing else goes on stdout.

**What changes for a shim.** Prosper lists it with `list` (at most every 2 s per namespace), uses `list` for
liveness and keep-awake, never moves its sessions to a newer dch (#2378), never runs dch's control-candidate
search, and offers the phone's raw ctl only when `info` names `compat_dch`. Actions, history and config-set run
in their 3b forms when `info` lists them; X-ray runs as `xray` when `info` lists it, else it is hidden.

## Checking your shim

The conformance kit runs your shim the way Prosper does and says, check by check, what Prosper would not accept
(#2497). Python 3, standard library only:

```
python3 -B scripts/dch-shim-conformance/check.py /Users/example/bin/my-shim [--verbose] [--only VERB...] [--timeout S]
```

- **Its own namespace.** Every call gets `DCH_SOCKET_DIR`, `XDG_STATE_HOME`, `XDG_CONFIG_HOME`, `XDG_RUNTIME_DIR`,
  `DCH_CONFIG` and `HOME` under one temp folder the kit makes and removes at the end (after killing the sessions it
  created, by name; never a row it did not create), with `DCH_SESSION`, `CLAUDECODE` and `CLAUDE_CODE_*` removed.
  When `list` in that fresh namespace is not `[]`, or a second namespace lists anything after the first `create`, the
  shim does not keep namespaces apart (say it talks to your default server): the kit stops there with one
  `FAIL setup` line and exit 1, before any other create, rename or kill, so none of your sessions is touched.
- **Prosper's argv.** Each call is the argv Prosper sends, from `scripts/dch-shim-conformance/argv.json`;
  `SessionBackendConformanceTests` builds every entry with Prosper's own code (`DchShimBackend` and the builders it
  rewrites), so the kit cannot drift from the app.
- **Bounded.** Each call is killed by its pid past `--timeout` (10 s; `say` 75 s). `list` and `read` also fail past
  Prosper's 4 s island bound.
- **One line per check**, then `N passed, N failed, N skipped`. Exit 0 only with no FAIL (2: a bad command line).
  - `PASS check  what was checked`.
  - `FAIL check  what Prosper wants, then what your shim did` (its exit status and the start of its stdout).
  - `SKIP check  why`: an optional verb `info` does not list (Prosper never runs it either), an X-ray form your shim
    answers `unsupported` or with an error (nothing to compare), or a check only a person can make.
- **Config isolation.** The `config-set` check sends clearing values (`config-set group --`, `config-set group_color --`), isolated only through `HOME`, `XDG_CONFIG_HOME` and `DCH_CONFIG`: keep your shim's config under those, or run the kit with `--only` and leave `config-set` out.
- `--only VERB...` runs those verbs' checks (`info`, a required verb, or an optional verb word); `info` and the first
  `create` always run, as every check needs them. `--verbose` prints every call, its exit and its stdout.

| Checks | What passes |
|---|---|
| `info`, `info.unknown-verb` | the handshake's keys and types; an unknown verb is exit 1 with `unsupported` |
| `list.empty`, `list.row`, `list.namespace` | `[]` in a fresh namespace; a row's required keys and the optional ones typed and in range; another `DCH_SOCKET_DIR` lists nothing |
| `create`, `create.name-taken`, `create.bad-name`, `create.group`, `create.literal-argv` | `create api -- /bin/cat` is listed within 2 s; `name_taken` again; `bad_name` for a leading `-` (or `unsupported`), `/`, a bidi or control code point, 256 bytes and `serve`; `--group`; `create api-c -- -kl` kills nothing |
| `read`, `read-ansi`, `read.no-session` | `{"screen", "cursor"}` (cursor optional, 1-based) or `no_mirror`; an error object for a missing session |
| `send`, `keys` | `{}` (`send` may answer `not_reading`) |
| `rename`, `rename-flag`, `rename-clear`, `rename.no-session` | `{}`, and `list`'s `alias` (when it has one) follows, an alias `--force` included; `no_session` |
| `attach.first-bytes`, `attach.echo`, `attach.resize`, `attach.detach` | on a pty the kit opens: screen bytes within 3 s; typed bytes come back; after a 100x30 `TIOCSWINSZ` `list`'s `cols`/`rows` say so (SKIP when `list` has no size: then check by hand that a resize redraws); closing the pty is exit 0 with the session still listed |
| `kill`, `kill.listed`, `kill.no-session`, `read.prefix`, `kill.prefix`, `name.semicolon` | `{}`, the session leaves `list` and the other stays; `no_session`; `read ap` and `kill ap` (a strict prefix of a live `api`) answer `no_session` and `api` stays; a name `api;` is created, read, sent to and killed beside `api`, which stays listed (SKIP when the shim answers `bad_name` to it) |
| `status`, `say`, `list-follow` | when listed: `{"state"}`; one JSON object; the first line is `list`'s array |
| `history`, `group-set`, `pin`, `unpin`, `stop`, `revive`, `restart`, `forget` | when listed: an array of named records; [action lines](#action-output) (`name` with `phase` or a final `result`) or the error object |
| `stop-shell`, `view-agent`, `passive`, `active`, `config-set` | when listed: their documented objects or the error object; `config-set` once per `config_keys` key |
| `xray.<form>` | when `xray` is listed: each form in `forms.json` (`chapter` and `answer` use the anchor and question id the earlier answers named) against its golden: every golden key your answer has carries the golden's JSON type, and the form's required keys are there. Values are never compared |

The kit is tested against `scripts/dch-shim-conformance/testdata/stub-shim.py` (state in a file in its namespace)
and broken copies of it (a wrong error code, a missing row key, a wrongly typed X-ray key).

## How Prosper finds dch

dch's own calls run `DchCommand.dchPath`: `Prosper.app/Contents/Resources/dch` first, then
`/opt/homebrew/bin/dch`, then a dev path, then `/usr/local/bin/dch` (`SessionBackends.bundledPath`). Control verbs
(history, revive, stop, restart, auto-allow probes) run the newest *trusted* candidate of the bundled one
(first, so it wins a version tie, #2505), Homebrew, `/usr/local/bin`, `~/.local/bin` and the login `PATH` (`Server/DchCommand.swift:40-117`). Neither
lookup ever finds a dch shim: a shim is only the Settings path, and replacing the bundled binary would break the
app's signature. The #2378 master move (`--restart NAME --json` with the bundled dch for every older local master,
`AgentIsland/AgentIslandController.swift:2179-2212`) runs only with the setting empty.

## Step 3 plan

**Protocol `SessionBackend`** (`app/Sources/ProsperEngineKernel/SessionBackend.swift`), `Sendable`,
every method synchronous and called off main, as today's `DchCommand` calls are. The backend files are UI-free
(Foundation only, no AppKit or SwiftUI type): the guard row `EngineHostTests.testTheSessionBackendFilesNameNoUIType`
reads `SessionBackend.swift`, `AgentSession.swift`, `AgentIslandPoller.swift`, `SessionFeed.swift`,
`AgentIslandCommands.swift`, `AgentIslandActions.swift`, `DchCommand.swift` and `DchListRow.swift` and fails on one.

| Method | One line |
|---|---|
| `info() -> BackendInfo?` | the handshake: interface, name, version, verbs (dch: from `--version` + Appendix C) |
| `list(dir:) -> [BackendSession]?` | one namespace's live sessions; nil = no answer |
| `followList(dir:onLine:onExit:) -> BackendChild?` | the streamed list (optional) |
| `attach(_ key:, create: [String]?, force: Bool, scrollback: Int?) -> BackendSpawn` | the client argv + env for a pty Prosper opens |
| `setPassive(_ key:, pid:, _ on: Bool) -> Bool` | optional |
| `spawn(_ key:, cwd:, argv:, env:, group:) -> BackendAction` | detached create |
| `kill(_ key:) -> BackendResult` | end one session |
| `rename(_ key:, alias:) -> BackendResult` | set or clear the alias |
| `read(_ key:, ansi:, cursor:) -> BackendScreen?` | screen bytes, caret, or `.noMirror` |
| `send(_ key:, text:) -> BackendResult` / `keys(_ key:, _ keys:)` / `say(_ key:, text:)` / `status(_ key:)` | input and agent state |
| `history(dir:, remote:) -> [DchHistoryRecord]?` | records (optional) |
| `act(_ verb: BackendVerb, dir:, onLine:) -> BackendAction` | revive, stop, restart, pin, unpin, forget, group-set, stop-shell, view-agent (optional each) |
| `xray(_ target:, _ form: XrayForm, stdin:) -> Data?` / `xrayFollow(...)` | X-ray (optional) |
| `config(set:) -> Bool` | auto-allow and group lines (optional) |
| `isLive(_ key:) -> Bool` / `activity(dirs:) -> [AgentSessionKey: TimeInterval]` | the side channels, answered from `list` by a non-dch backend |

`DchBackend` implements it by moving today's `DchCommand` bodies behind it unchanged (same argv, env, bounds,
parsers), so step 3 has no behaviour change and every existing seam (`dchPathOverride`, `remoteStandIn`, the
controller's `controlDch`) becomes a test backend.

**Order of files moved behind it, by call count** (`rg -c 'DchCommand\.|runIsland|runCapturingBoth|dchPath'`,
37 files, 290 references; `SessionBackend/SessionBackend.swift` 29 and `Server/DchCommand.swift` 21 are the
backend itself and do not move): `AgentIsland/AgentIslandController.swift` 43, `Server/DchConnection.swift` 25,
`AgentWindow/XrayPanel.swift` 21, `AgentIsland/AgentIslandView.swift` 18, `AgentWindow/AgentTerminal.swift` 17,
`AgentIsland/AgentIslandActions.swift` 16, `AgentWindow/AgentWindowModel.swift` 15, `Server/DchCtl.swift` 11,
`TextViewer/TerminalEditor.swift` 9, `Server/DchSessionServer.swift` 7, `AgentWindow/XrayRequests.swift` 6,
`AgentIsland/AgentIslandModel.swift` 6, then 23 files with 1-5 each (mostly X-ray). Argv builders that do not call `DchCommand` (the `AgentIsland.*Args`
statics, X-ray `*Args`) move as a second wave, about 40 more sites.

**Size:** one new folder (protocol, `DchBackend`, value types: about 3 files), about 35 files edited, about
280 call sites rewritten, most of them mechanical (`DchCommand.runIsland(args:env:)` to `backend.list(dir:)`
and the like). `DchCtl` (the phone's ctl allowlist) stays dch-argv by design: it forwards the phone's dch argv
and is offered only when the backend is dch or claims `compat_dch` ([Q4](#rulings)). Suggested split:
3a core verbs + attach (no X-ray, done in #2494), 3b actions, history and config-set (done in #2495), 3c X-ray
(the `xray` verb, done in #2496), each its own PR.

**Conformance kit (step 4)** runs against a backend path in a temp namespace (`DCH_SOCKET_DIR` and
`XDG_STATE_HOME` under a temp dir, never the user's): `info` shape; `create` then `list` shows it
within 2 s; attach on a pty echoes typed bytes and follows a resize; `read` returns the screen (and exit 3 when
declared mirror-less); `send` and `keys`; `rename` round trip; `kill` and the `no_session` error;
name-rule refusals (leading `-`, `/`, bidi, 256 bytes); `-- -kl` as a command never kills; timing (list under
4 s, read under 4 s); and for each declared optional verb its golden JSON. The same runner then runs against
the real dch to prove the kit matches today's behaviour.

## Rulings

Ruled 2026-12-08/09 (operator for Q1, Q2 and the dch shim form); step 3a (#2494) builds Q1, Q3, Q4 and Q5.

1. **Q1, finding a backend (operator):** a Settings field "dch shim" (Agent Sessions); empty is the bundled dch.
   Consequence: the #2378 master move and the control-candidate search run only with the setting empty; a set path
   must be absolute, an executable regular file owned by you or root and not group- or world-writable, else
   Settings says why and the bundled dch is used.
2. **Q2, X-ray (operator):** an optional `xray` verb with dch's JSON as its definition. Consequence: the X-ray panel
   hides for a backend that does not declare it (built in 3c, #2496).
3. **Q3, versioning:** the `info` handshake (`interface` "major.minor", `name`, `version`, `verbs`, optional
   `compat_dch`). Consequence: dch is recognised by the empty setting, never by probing; its verbs come from
   `--version` through Appendix C; dch is not changed.
4. **Q4, the phone's raw ctl:** offered only for dch or a dch shim whose `info` sets `compat_dch`; otherwise
   `ctl` and `ctl-cancel` leave the handshake's ops and a ctl request is refused. Consequence: the phone's typed
   frames (list, attach, create, kill, rename) work with any backend; raw dch argv does not.
5. **Q5, side channels:** a dch shim is listed through `list` only. Consequence: the socket-dir stats, the
   liveness connect and the record files stay dch optimisations; keep-awake reads `activity_epoch`.
6. **The dch shim form (operator, 2026-12-09):** the third-party program is a "dch shim" and interface 1.0 is
   uniform subcommands with one JSON value out and the fixed error object, so rex, herdr, cmux and the like
   integrate the same way. `--force` goes before `--create` (after `--` every word is the program's).

## Appendix A: inventory

Every way Prosper reaches dch, by area. `L` = local session verb, `R` = also used for the phone (remote-frames).
Paths are under `app/Sources/ProsperApp`.

### Install and upgrade

| What | Detail | file:line |
|---|---|---|
| Bundled binary | `scripts/bundle.sh` copies a dch build into `Contents/Resources/dch` and signs it | `scripts/bundle.sh:117-133`, `:328-333` |
| Attach path | bundled, `/opt/homebrew/bin/dch`, a developer checkout path, `/usr/local/bin/dch`, else `dch` on PATH | `Server/DchCommand.swift:16-19` |
| Control path | Homebrew, bundled, `/usr/local/bin`, `~/.local/bin`, login PATH; trusted owner/mode filter; newest version wins | `Server/DchCommand.swift:40-117` |
| Version probe | `--version` = `dch X.Y.Z`, cached per path+mtime, 4 s, 60 s timeout memory | `Server/DchCommand.swift:147-163` |
| Build probe | `--build` = `full`/`lite`, cached per path@version | `AgentIsland/AgentIslandController.swift:2217-2233` |
| Gate | binary >= verb minimum and >= every live master version | `Server/DchCommand.swift:188-192` |
| Master move (#2378) | `--restart NAME --json` with the bundled (or a newer control) dch for masters older than it, by name, one at a time | `AgentIsland/AgentIslandController.swift:2179-2212`, `AgentIsland/AgentIslandActions.swift:614-625` |

### Lifecycle

| Verb | argv | file:line |
|---|---|---|
| list | `--ls-json`, fallback `-lj` | `AgentIsland/AgentIslandModel.swift:733-759`, `Server/DchCommand.swift:289-331` R |
| list follow | `--ls-json --follow` | `AgentIsland/AgentIslandPoller.swift:162`, `:299-301` |
| remote list | `--ls-json --remote [--follow]` | `AgentWindow/AgentWindowModel.swift:1792`, `:2452` |
| attach (window) | `-E -a NAME [--scrollback N]` / `-E --host H -a NAME` | `AgentWindow/AgentTerminal.swift:42-77` |
| attach (phone) | `-E [-f] -n NAME [-- ARGV]` on a PtyChild | `Server/DchCommand.swift:243-270`, `Server/DchConnection.swift:979` R |
| attach (Terminal app) | `/usr/bin/env DCH_SOCKET_DIR=DIR dch -n NAME`; copy text `dch -n NAME` | `AgentIsland/AgentIslandModel.swift:811-828`, `AgentIsland/AgentIslandController.swift:2740`, `:2785` |
| create (detached) | `--spawn NAME [--group G] -- ARGV` | `AgentIsland/AgentIslandActions.swift:1674-1677` |
| create (remote) | `--host H --spawn NAME [--group G] --cwd PATH -- ARGV` | `AgentWindow/AgentNewSession.swift:454` |
| create (editor) | `-E -n NAME -- EDITOR FILE` | `TextViewer/TerminalEditor.swift:67-71` |
| kill | `-k NAME` | `AgentIsland/AgentIslandActions.swift:1138`, `Server/DchCommand.swift:513-516` R, `TextViewer/TerminalEditor.swift:199-208` |
| rename | `-m NAME ALIAS` | `AgentIsland/AgentIslandActions.swift:477-480`, `Server/DchCommand.swift:520-525` R |
| stop | `--stop NAME... --json` | `AgentIsland/AgentIslandActions.swift:1109` |
| restart | `--restart NAME --include-agents [-f] --json`; `--restart --all --include-agents [-f] --json` | `AgentIsland/AgentIslandActions.swift:605-610` |
| history | `--history --json` (records: name, alias, cwd, argv, started, updated, ended, end, agent{kind,session_id,name,cwd,launch,config_dir}, pinned, file, codex{thread_id,home}) | `AgentIsland/AgentIslandActions.swift:283-287` R |
| remote history | `--history --json --remote` | `AgentWindow/AgentWindowModel.swift:1786` |
| revive | `--revive NAME\|FILE.json [--as NEW] [--no-message] [--unset K] [--env K=V] --json`; `--revive --all [--no-message] --json` | `AgentIsland/AgentIslandActions.swift:393-422`, `AgentPool/AgentPoolSessionEnv.swift:23-26` R |
| pin / unpin / forget | `--pin\|--unpin\|--forget NAME... --json`; `--forget --all --json` | `AgentIsland/AgentIslandActions.swift:1048-1051` R |
| stop shell | `--stop-shell NAME ID --json` | `AgentWindow/AgentWindowModel.swift:1655` |
| view agent | `--view-agent NAME ID\|main --json` | `AgentWindow/AgentWindowModel.swift:1710` |
| orphan sweep | `ps -axo pid=,ppid=,tty=,command=`, SIGHUP/SIGKILL | `Server/DchCommand.swift:206-240` |

### Terminal I/O

| What | Detail | file:line |
|---|---|---|
| pty bytes | Prosper writes input to and reads screen from the client's pty | `Server/PtyChild.swift`, `AgentWindow/AgentTerminal.swift` |
| resize | `TIOCSWINSZ` on the pty master | `Server/PtyChild.swift:164-205` |
| phone data / resize frames | 0x10 / 0x05 forwarded to that pty | `Server/DchConnection.swift:24`, `:65`, `:618-622` R |
| env | `TERM=xterm-256color`, `COLORTERM=truecolor`, no `DCH_SESSION`, `DCH_SOCKET_DIR` | `Server/DchCommand.swift:265-281` |
| passive / active | `--passive\|--active NAME --pid PID` | `AgentWindow/AgentTerminal.swift:628-653` |
| read screen | `--read NAME --ansi --cursor`, fallback `--read NAME --ansi`; island `--read NAME` | `Server/DchCommand.swift:354-364` R, `AgentIsland/AgentIslandController.swift:3023`, `Control/ControlSessionsRead.swift:15-19` |
| send text | `--send NAME -- TEXT` | `AgentIsland/AgentIslandController.swift:3018` |
| keys | `--keys NAME KEY...` | `AgentIsland/AgentIslandController.swift:3026` |
| say | `--say NAME --json -- TEXT`; `--say NAME... --json -- TEXT` | `AgentIsland/AgentIslandController.swift:3027-3030`, `AgentIsland/AgentIslandActions.swift:947` |
| clipboard | OSC 52 in the screen stream, allowed only while the pane is shown | `AgentWindow/AgentTerminal.swift:1065-1072` |

### State and events

| What | Detail | file:line |
|---|---|---|
| list row keys | see [list](#list) | `Server/DchCommand.swift:307-331`, `AgentWindow/AgentWindowModel.swift:10-67` |
| status | `--status NAME`; words `working idle done` mean "not waiting" | `AgentIsland/AgentIslandController.swift:3024`, `AgentIsland/AgentIslandPrompt.swift:943-944` |
| socket dir scan | `.sock`, `.sock.act/.state/.alias/.meta/.ver` mtimes | `AgentIsland/AgentIslandPoller.swift:34-69` |
| activity, keep-awake | `.sock.act` mtimes; `.sock` presence | `Server/DchCommand.swift:423-462` |
| liveness | connect to `.sock`, 100 ms | `Server/DchCommand.swift:495-510` |
| local clients | `.sock.client.<pid>` + `KERN_PROCARGS2` of that pid | `AgentIsland/AgentIslandModel.swift:1023-1042`, `:1085-1100` |
| live records | `$XDG_STATE_HOME/dch/sessions/<slug>/<name>.json` | `AgentIsland/AgentIslandActions.swift:1523-1555` |
| namespaces | default, isolated `~/.config/prosper/dch-isolated` | `Server/DchCommand.swift:376-401`, `AgentIsland/AgentIslandModel.swift:714-729` |

### Transcript and history

| What | Detail | file:line |
|---|---|---|
| transcript mapping | `claude_session_id`, `transcript_path`, `claude_foreground` in `--ls-json` (dch 1.30+) | `AgentWindow/AgentWindowModel.swift:10-67`, `AgentWindow/AgentTranscriptModel.swift:399`, `:488-500` |
| transcript file | the agent's JSONL, read by Prosper | `AgentWindow/AgentTranscriptModel.swift`, `AgentWindow/TranscriptDecoder.swift` |
| history records | see lifecycle | `AgentIsland/AgentIslandActions.swift:283-287` |

### X-ray data

| What | argv | file:line |
|---|---|---|
| chapters / tasks / memory / questions / schedules | `--xray T [--tasks\|--memory\|--questions\|--schedules] --json` | `AgentWindow/XrayPanel.swift:80-83`, `:1304-1317`, `AgentWindow/XrayPoller.swift:141-248`, `Control/ControlXrayReads.swift:55-97` |
| search | `--xray T --search TEXT\|- [--scope project] --json` | `AgentWindow/XrayPanel.swift:86-88`, `AgentWindow/XraySearch.swift:200-230` |
| chapter | `--xray T --chapter ANCHOR --json` | `AgentWindow/XrayPanel.swift:90` |
| ref | `--xray T --ref TEXT --scope S --full --json`; `--budget-ms N` | `AgentWindow/XrayRefCard.swift:460-480` |
| recap | `--xray T --since EPOCH --json` | `AgentWindow/XrayRecap.swift:135` |
| requests | `--xray T --requests --json`; `--xray --requests --json` | `AgentWindow/XrayRequests.swift:226`, `:413` |
| answer | `--xray T --answer QID - --json --notify N` (text on stdin) | `AgentWindow/XrayAnswer.swift:12` |
| clear | `--xray T --clear ...` | `AgentWindow/AgentTerminal.swift:1179`, `AgentWindow/XrayRequests.swift:89-117` |
| follow | `--xray T --follow [--tasks --memory] [--schedules] --json` (stream) | `AgentWindow/XrayFollow.swift:569-571`, `:119` |
| record target | `FILE.json` for an ended session | `AgentWindow/XrayPanel.swift:73-79` |
| phone ctl | `--xray` allowlist, per-flag version gates | `Server/DchCtl.swift:84-175`, `:316-470` R |

### Groups and layouts

| What | Detail | file:line |
|---|---|---|
| group set | `--group-set NAME G\|--auto --json` | `AgentIsland/AgentIslandActions.swift:530-534` |
| group on spawn | `--group G` | `AgentIsland/AgentIslandActions.swift:1675`, `AgentWindow/AgentNewSession.swift:454` |
| group config | `group = NAME = REGEX`, `group_color = ...` lines in dch's config | `AgentIsland/DchConfigWriter.swift:78-110`, `:270-290`, `AgentIsland/AgentIslandController.swift:2285-2300` |
| list keys | `group`, `group_manual` | `Server/DchCommand.swift:325` |

Layouts (panes, tabs) are Prosper's own and never reach dch.

### Config and auto-allow

| What | Detail | file:line |
|---|---|---|
| path | `$DCH_CONFIG` / `$XDG_CONFIG_HOME/dch/config` / `~/.config/dch/config` | `AgentIsland/DchConfigWriter.swift:27-33` |
| owned keys | `auto_allow`, `sidekick_pattern`, `group`, `group_color`; last line wins; atomic write | `AgentIsland/DchConfigWriter.swift:259-290` |
| read back | `--config` normalised listing must contain `auto_allow = true` | `AgentIsland/AgentIslandController.swift:2592`, `:3076-3086` |
| list key | `auto_allowed` | `Server/DchCommand.swift:321` |

### Clipboard and perf

No dch verb for the performance tools or clipboard history: see
[What Prosper actually speaks today](#what-prosper-actually-speaks-today).

An image pasted or dropped into a session of another Mac goes onto that Mac's clipboard with
`dch --put-image HOST --json` (dch 1.304.0, the image on stdin, 32 MiB at most), and Control-V follows once dch exits 0.
It replaces what was on the other Mac's clipboard and stays there afterwards, as with a picture sent from the phone.
Escape stops it on its way. Below 1.304.0 nothing is sent. Text pastes as in a local session.

Any other file, or several (20 at most, 32 MiB each), go with `dch --put-file HOST NAME --json` (dch 1.310.0 on both
Macs, the bytes on stdin, one after another), each into a new private folder there. All are checked before the first is
sent. Once all arrived their paths there are typed as one paste, escaped as a local drop's; if one fails nothing is typed.
The path comes from another machine: `DchPutFile.arrived` takes it only when it is absolute, holds no control or unseen
character, and ends in the name sent. A folder and a file its app only promises are refused with a line.

A file link clicked in a session of another Mac is read with `dch --host H --read-file NAME PATH --json` (dch 1.309.0 on
both Macs, 1 MiB of text at most) and shown read-only in the Text Viewer, from memory alone:
`ProsperApp/AgentWindow/AgentFarFile.swift`.

### Environment variables

| Variable | Use | file:line |
|---|---|---|
| `DCH_SOCKET_DIR` | the namespace, set on every call | `AgentIsland/AgentIslandCommands.swift:7-13` (7 sites that set it) |
| `DCH_SESSION` | removed from every child env | `Server/DchCommand.swift:276`, `:606`, `AgentIsland/AgentIslandCommands.swift:11` |
| `DCH_CONFIG`, `XDG_CONFIG_HOME` | config path | `AgentIsland/DchConfigWriter.swift:27-30` |
| `XDG_STATE_HOME` | record files | `AgentIsland/AgentIslandActions.swift:1538-1539` |
| `XDG_RUNTIME_DIR` | default namespace | `Server/DchCommand.swift:405` |
| `TERM`, `COLORTERM` | attach | `Server/DchCommand.swift:265-273` |
| `DCH_AGENT_TIMEOUT_MS`, `DCH_AGENT_STEP_MS`, `DCH_AGENT_LAND_MS` | dch's own; Prosper sizes its bounds after their defaults, never sets them | `AgentIsland/AgentIslandActions.swift:1836-1847`, `Server/DchCtl.swift:20-22` |

## Appendix B: exit codes and error text Prosper reads

| Verb | Exit / text | Meaning to Prosper | file:line |
|---|---|---|---|
| any | -1 | could not run | `Server/DchCommand.swift:654` |
| `--read` | 3 | no screen mirror (lite build or no VT) | `AgentIsland/AgentIslandController.swift:3048-3052` |
| `--send` | 1 + `input dropped` | not delivered | `AgentIsland/AgentIslandController.swift:3019` |
| `-k` | 0 + `killed: NAME` / 1 + `no session: NAME` | killed / gone already | `AgentIsland/AgentIslandActions.swift:1143-1152` |
| `-m` | `no session: NAME`, `dch: name looks like a session_id` | mapped to Prosper's words | `Server/DchCommand.swift:535-548` |
| `--put-image` | 0 / 4 / 6 / 7 / 8, any other | the host has it / refused / takes no images / lost, it may have arrived / too large / failed | `ProsperDCH/DchPutImage.swift` |
| `--ls-json --follow` | 2 | unsupported, poll instead | `AgentIsland/AgentIslandPoller.swift:338` |
| `--spawn` | `dch: NAME: <why>`, last such stderr line | shown | `AgentIsland/AgentIslandActions.swift:1695-1703` |
| remote `--spawn` | 6 + `does not support --group`; `no such directory`; `--allow-create`; 7 or `: unreachable` | older host, bad folder, host forbids create, unreachable | `AgentWindow/AgentNewSession.swift:474-482` |
| `--xray --search --scope` | 1 / 6 | scope unsupported on that host / error | `AgentWindow/XraySearch.swift:208-230` |
| `--xray --follow --tasks` | `bad usage: --tasks and --follow` | older dch, retry without | `AgentWindow/XrayFollow.swift:654` |
| phone ctl follow | `dch: busy` | retry once after 1 s | `Server/DchCtl.swift:89-90`, `:757` |
| action lines | `result` `failed`/`interrupted`, `reason` `pinned` | failure, "pinned, unpin it first" | `AgentIsland/AgentIslandActions.swift:106`, `:1053` |
| `--stop-shell` | `{"result":"ok\|failed","reason"}` | row text | `AgentWindow/AgentWindowModel.swift:1658-1666` |
| `--view-agent` | `view moved to main` | moved | `AgentWindow/AgentWindowModel.swift:1725` |
| history `end` | `exit 0`, `exit N`, `killed`, `stopped`, `signal N [from PID CMD]`, empty | end label | `AgentIsland/AgentIslandActions.swift:295-325` |

## Appendix C: version gates

Each is "the first dch that has it"; below it Prosper hides or refuses the feature.

| Minimum | Feature | file:line |
|---|---|---|
| 1.24.0 | control verbs (stop, editor), master can stop | `Server/DchCommand.swift:30` |
| 1.24.1 | restart | `AgentIsland/AgentIslandActions.swift:151` |
| 1.25.0 | history edit (pin, forget) | `AgentIsland/AgentIslandActions.swift:156` |
| 1.27.0 | revive `--no-message` | `AgentIsland/AgentIslandActions.swift:158` |
| 1.28.1 / 1.28.2 / 1.28.3 | record files, revive by file, ended-record hold | `AgentIsland/AgentIslandActions.swift:160-165` |
| 1.29.0 / 1.29.2 | master auto-allow / installed `--config` listing | `AgentIsland/AgentIslandController.swift:3077-3078`, `AgentIsland/DchConfigWriter.swift:22` |
| 1.30.0 | auto-allow hand-off; transcript mapping | `AgentIsland/DchConfigWriter.swift:13`, `AgentWindow/AgentTranscriptModel.swift:399` |
| 1.41.0 | remote spawn | `AgentWindow/AgentNewSession.swift:447` |
| 1.62.0 | remote list follow | `AgentWindow/AgentWindowModel.swift:1791` |
| 1.65.0 / 1.84.0 | X-ray text on stdin (phone / window) | `Server/DchCtl.swift:162`, `AgentWindow/XrayPanel.swift:99` |
| 1.78.0 | X-ray tasks | `AgentWindow/XrayTasks.swift:5` |
| 1.91.0 | X-ray for the phone | `Server/DchCtl.swift:99` |
| 1.94.0 | revive `--env`/`--unset` | `AgentIsland/AgentIslandActions.swift:167` |
| 1.110.0 | X-ray search scope | `AgentWindow/XraySearch.swift:46` |
| 1.113.0 | X-ray recap `--since`, `--no-github` | `AgentWindow/XrayRecap.swift:37`, `AgentWindow/XrayRefCard.swift:470`, `Server/DchCtl.swift:112` |
| 1.124.0 | group config lines | `AgentIsland/DchConfigWriter.swift:24` |
| 1.130.0 | passive / active clients | `Server/DchCommand.swift:33` |
| 1.171.0 / 1.187.0 / 1.189.0 | X-ray questions / schedules / answer, notify (phone) | `Server/DchCtl.swift:113-115` |
| 1.174.0 | X-ray of an ended record | `AgentWindow/XrayPanel.swift:79` |
| 1.189.0 | Codex revive | `AgentIsland/AgentIslandActions.swift:169` |
| 1.196.0 / 1.202.0 | group set / remote group | `AgentIsland/AgentIslandActions.swift:518-520` |
| 1.223.0 / 1.225.0 | X-ray prompts, refs, limit / exclusion text (phone) | `Server/DchCtl.swift:103-107` |
| 1.304.0 | an image onto another Mac's clipboard | `ProsperDCH/DchPutImage.swift` |
| 1.305.0 | the groups of other Macs, in one lasting answer (`--with-hosts`) | `ProsperDCH/AgentRemoteFollow.swift` |
