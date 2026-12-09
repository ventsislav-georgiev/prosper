# Write a dch shim in an afternoon (#2498)

A dch shim puts another terminal multiplexer behind Prosper: tmux, rex, herdr, cmux, or your own. It is one
executable that takes a verb and prints JSON. This guide is the short path; [session-backend.md](session-backend.md)
(interface 1.0) is the contract and wins where the two differ. A working shim over tmux is in
`scripts/dch-shim-tmux/dch-shim-tmux` (Python 3, standard library only); the conformance kit in
`scripts/dch-shim-conformance/` tells you, check by check, what Prosper would not accept.

## Contents

- [The shape of a call](#the-shape-of-a-call)
- [The verbs](#the-verbs)
- [The error codes](#the-error-codes)
- [Session names](#session-names)
- [The pty attach contract](#the-pty-attach-contract)
- [The literal-argv rule](#the-literal-argv-rule)
- [Isolation by DCH_SOCKET_DIR](#isolation-by-dch_socket_dir)
- [Timing bounds](#timing-bounds)
- [Running the kit](#running-the-kit)
- [Checklist](#checklist)
- [Walkthrough: the tmux reference shim](#walkthrough-the-tmux-reference-shim)
- [Target: rex](#target-rex)
- [Target: herdr](#target-herdr)
- [Target: cmux](#target-cmux)
- [Typed input: the quoting caveat](#typed-input-the-quoting-caveat)

## The shape of a call

```
<shim> <verb> [NAME] [flags] [-- WORDS...]
```

- One lower-case verb first, the session name second, flags after it, then `--` and the words that belong to the
  program or the user. After `--` every word is literal: an alias `--force` or a program word `-kl` is never a flag.
- Prosper runs the shim directly with an argv, never through a shell. stdin is `/dev/null` for every verb but attach.
- Success: exit 0 and one JSON value on stdout (most verbs print `{}`). Unknown keys in your output are ignored.
- Failure: exit 1 and one error object on stdout (next section). Nothing Prosper reads goes to stderr.
- Set the path in Settings, Agent Sessions, "dch shim": absolute, a regular executable owned by you or root, not
  group- or world-writable.

## The verbs

Required (every shim answers them):

| Verb | Prints | Notes |
|---|---|---|
| `info` | `{"interface":"1.0","name":"...","version":"...","verbs":[...],"config_keys":[]}` | the first call, bounded at 4 s; `verbs` turns optional verbs on |
| `list` | `[{"name","activity_epoch","state"}, ...]` | `state` is `working`, `idle`, `blocked`, `done` or `""`; optional `alias`, `cwd`, `cols`, `rows`, `group`, ... |
| `attach NAME [--force] [--create [--cwd DIR] -- ARGV...]` | the session's screen, on Prosper's pty | see [the pty contract](#the-pty-attach-contract) |
| `create NAME [--group G] [--cwd DIR] -- ARGV...` | `{}` | detached; `name_taken`, `bad_name`, `failed` |
| `kill NAME` | `{}` | `no_session` when missing; never more than that one session |
| `rename NAME -- ALIAS` | `{}` | empty ALIAS clears; `list`'s `alias` follows |
| `read NAME [--ansi]` | `{"screen":"...","cursor":{"row":R,"col":C}}` | cursor optional and 1-based; `--ansi` keeps SGR colour; `no_mirror` when there is no screen |
| `send NAME -- TEXT` | `{}` | literal text, no Enter; `not_reading` when the program is not reading |
| `keys NAME KEY...` | `{}` | named keys: `enter`, `escape`, `tab`, `up`, `down`, `left`, `right`, `backspace`, `ctrl+c`, ... |

Optional (list them in `info`'s `verbs` only when your backend honours them faithfully; Prosper hides the feature
otherwise, which is better than a feature that lies): `status`, `say`, `list-follow`, and the 3b/3c verbs
(`history`, `revive`, `stop`, `restart`, `pin`, `unpin`, `forget`, `group-set`, `stop-shell`, `view-agent`,
`passive`/`active`, `config-set`, `xray`). Their forms are in session-backend.md, "Optional verbs".

## The error codes

Exit 1 with `{"error":{"code":"no_session","message":"no session api"}}` on stdout. `message` is one line for a
person (Prosper shows up to 300 characters). `code` is one of:

| code | when |
|---|---|
| `no_session` | no session of that name in this namespace (kill, rename, read, send, keys) |
| `bad_name` | the name breaks the rules below, or your backend's own rule |
| `name_taken` | create of a name that is live (Prosper compares names case-folded) |
| `no_mirror` | read: this session keeps no screen |
| `not_reading` | send: the program is not reading input (counted as not delivered) |
| `unsupported` | a verb or flag you do not have (an unknown verb must answer this) |
| `failed` | anything else |

Any other code is read as `failed`.

## Session names

Refuse with `bad_name`: empty, more than 255 bytes, a leading `-`, a `/`, a control or bidi code point (U+061C,
U+200E, U+200F, U+202A-U+202E, U+2066-U+2069), and the word `serve`. Add your backend's own rule when it has one
(tmux has no `.` or `:` in a session name, so the tmux shim refuses those too rather than let tmux rename the
session behind Prosper's back).

## The pty attach contract

`attach` runs on a pty Prosper opened, as that pty's controlling terminal:

- Bytes Prosper writes to the pty are the user's raw input; pass them through. No in-band detach key, no prefix key.
- Bytes you write are the screen: VT/xterm, 24-bit colour, OSC 8 links and OSC 52 clipboard passed through.
- A resize is `TIOCSWINSZ` and the SIGWINCH it raises; the last active client sets the session's size.
- First screen bytes within a frame or two.
- Prosper detaches by closing the pty (or killing your pid). Exit 0 when the session lives on; any other exit means
  "the session ended". Print no detach banner and nothing else on stdout.
- With `--create`: start the session (ARGV, or your default shell when empty) when it is missing, else attach.
  `--force` takes the session over from its other clients.

A backend with no pty client (a GUI app) cannot offer attach: answer `unsupported` and Prosper has no embedded
terminal for it.

## The literal-argv rule

`create NAME -- ARGV...` and `attach NAME --create -- ARGV...` give the program's argv word by word. Run it as exec
argv (no shell): `-- /bin/sh -c 'echo a  b'` is three words, and `-- -kl` is one program word, never a flag of
yours or of your backend's CLI. The kit's `create.literal-argv` check runs `create api-c -- -kl` and fails if
anything else died. A backend that only takes a command line as typed input must shell-quote every word (see
[the quoting caveat](#typed-input-the-quoting-caveat)).

## Isolation by DCH_SOCKET_DIR

Prosper sets `DCH_SOCKET_DIR` on every call: the namespace. Two values must never see each other's sessions, and a
namespace the shim has never seen lists `[]`. Treat the value as an opaque key and derive your backend's server,
socket or tag from it (a socket file inside it is simplest). The kit checks this first: when a fresh namespace is
not `[]`, or a second namespace lists the first one's session, it stops with `FAIL setup` before any rename or kill,
so a shim that talks to your default server never touches your own sessions. Refusing to run without
`DCH_SOCKET_DIR` (error `failed`) is the safe default.

## Timing bounds

| Call | Bound (then SIGKILL to your pid, read as "no answer") |
|---|---|
| `info` | 4 s |
| `list`, `read`, `send`, `keys`, `status` | 4 s; `list` and `read` are on the island's hot path: aim for tens of ms |
| phone-driven `list`, `read`, `rename`, `kill` | 10 s |
| `say` | 70 s |
| create / revive (idle) | 300 s |
| `list` poll | at most every 2 s per namespace |

Interpreter start-up counts: a `#!/usr/bin/env python3` that resolves to a version-manager shim (pyenv, asdf) can
add half a second per call. Point the shebang at a direct interpreter if that bites.

## Running the kit

```
python3 -B scripts/dch-shim-conformance/check.py /Users/example/bin/my-shim --verbose
```

The kit makes a temp namespace (`DCH_SOCKET_DIR`, `HOME`, `XDG_*`, `DCH_CONFIG` all under one temp folder), runs
your shim with Prosper's exact argv, and kills only the sessions it created. One `PASS`, `FAIL` or `SKIP` line per
check, then `N passed, N failed, N skipped`; exit 0 only with no FAIL. `SKIP` is expected for every optional verb
`info` does not list. `--only VERB...` narrows the run while you work on one verb.

## Checklist

1. `info` prints interface `"1.0"`, your name and version, and only the verbs you really offer.
2. An unknown verb answers `unsupported`.
3. Every call reads `DCH_SOCKET_DIR` and talks to that namespace only; a fresh one lists `[]`.
4. `list` rows have `name`, an integer `activity_epoch` and a `state` from the fixed set (`""` when unknown).
5. Names are checked before your backend sees them (`bad_name`); create of a live name is `name_taken`.
6. Every target is exact: no prefix or fuzzy match, so `kill ap` never kills `api` (the kit's `kill.prefix`).
7. `create` runs ARGV as exec words (or quotes each one); `-- -kl` kills nothing.
8. `rename` takes the alias after `--`; `--force` and `""` are aliases like any other.
9. `read` gives the screen (plain; SGR with `--ansi`) and a 1-based cursor when you have one.
10. `send` types text with no Enter; `keys` maps dch key names to your backend's names.
11. `attach` on a pty: first bytes fast, input through, resize followed, exit 0 on pty close while the session lives.
12. Every refusal is exit 1 with the error object; every answer is one JSON value.
13. `list` and `read` answer in tens of milliseconds.
14. Config lives under `HOME`, `XDG_CONFIG_HOME` or `DCH_CONFIG`: the kit's `config-set` check sends clearing values
    (`group --`, `group_color --`) and isolates only those; otherwise run it with `--only` and leave `config-set` out.
15. The kit says `0 failed`.

## Walkthrough: the tmux reference shim

`scripts/dch-shim-tmux/dch-shim-tmux` passes the kit (33 passed, 0 failed, 17 skipped: the optional verbs it
does not list). Needs tmux 3.2 or later on `PATH` (`new-session -e`). How each piece maps:

- **Isolation.** Every tmux call is `tmux -f /dev/null -S "$DCH_SOCKET_DIR/tmux.sock" ...`: one tmux server per
  namespace, never the user's default server, never `~/.tmux.conf`. No socket file means no server, so `list` is
  `[]` without running tmux; a stale socket ("no server running", "error connecting") is also no sessions. tmux's own
  `exit-empty` ends a namespace's server once its last session is killed. `TMUX` and `TMUX_PANE` are removed from
  the environment so a call from inside another tmux never nests into it. Without `DCH_SOCKET_DIR` every verb but
  `info` answers `failed`.
- **Server options.** Before each create (in the same tmux call, joined with tmux's `;` argument): `status off`
  (the window gets every pty row, so `list`'s `rows` matches the pty), `prefix None` and `prefix2 None` (every byte
  the user types reaches the program), `escape-time 0`, and `terminal-overrides ,*:Tc` (24-bit colour).
- **Exact targets.** A bare tmux target prefix-matches (`api` would hit `api-qa` when `api` is gone). The shim
  targets sessions as `=NAME` and panes and session options as `=NAME:`.
- **info.** The 8 required verbs, `config_keys` empty. `status` is left out (tmux has no agent state: it would
  always say `""`), `say` is left out (tmux cannot tell when pasted text has shown), `list-follow` is left out.
- **list.** `list-sessions -F` with `#{session_name}`, `#{session_activity}` (activity_epoch), `#{pane_current_path}`
  (cwd), `#{window_width}`/`#{window_height}` (cols/rows), and the `@dch_alias`/`@dch_group` user options. `state` is
  always `""`. Each number is checked (digits, length, range) before it becomes an int.
- **create.** Name rules, then `name_taken` when a live name matches case-folded, then `new-session -d -s NAME
  [-c DIR] -e K=V... -- /usr/bin/env -- ARGV...`. The `-e` pairs carry the call's environment into the session.
  `/usr/bin/env --` is there because tmux runs a single command word through `sh -c`; with two or more words it
  execs them directly, so every word stays literal. `--group G` is stored as `@dch_group` and listed as `group`.
- **attach.** `attach-session [-d] -t =NAME` (`-d` for `--force`), or with `--create` the server options plus
  `new-session -A [-D] -s NAME ...`. tmux runs as a child, not exec'd: when Prosper closes the pty the tmux client
  is hung up and exits 1, so the shim checks `list` and exits 0 when the session lives on (a detach), 1 otherwise.
  The shim's own SIGHUP is caught (a handler, not `SIG_IGN`, which tmux would inherit); SIGWINCH from the kernel
  reaches tmux in the same process group. `-u` tells the client the terminal is UTF-8.
- **Trailing `;`.** tmux splits commands on an argument ending in `;` (and turns a trailing `\;` into `;`), so every
  user-derived word (send text, ARGV words, `-e K=V`, `-c DIR`, key names, and the session name in `-s NAME` and `=NAME` targets) that ends in `;` is passed with that `;`
  escaped as `\;` (`word()`); the shim's own `;` separators are separate arguments and stay bare.
- **kill.** `kill-session -t =NAME`; tmux's "can't find session" is `no_session`.
- **rename.** `set-option -t =NAME: @dch_alias VALUE`. The value is JSON-encoded (ASCII, no tab or newline) so
  `list`'s tab-separated line stays whole; `list` decodes it. tmux's own session name never changes.
- **read.** `capture-pane -p [-e] -t =NAME:` then `display-message -p '#{cursor_y} #{cursor_x}'` in the same tmux
  call; the cursor is 0-based in tmux and 1-based in the interface.
- **send.** `send-keys -t =NAME: -l -- TEXT` (`-l`: literal, never a key name; no Enter).
- **keys.** dch names to tmux names: `enter` Enter, `escape`/`esc` Escape, `tab` Tab, `shift+tab` BTab, `space`
  Space, `backspace` BSpace, `delete` DC, `up`/`down`/`left`/`right`, `home`/`end`, `pageup` PPage, `pagedown`
  NPage, `f1`-`f12`, `ctrl+x` C-x, `alt+x` M-x, and any single printable character. An unknown name is
  `unsupported` rather than typed as text.

## Target: rex

rex (Superlogical): a libghostty terminal with a built-in multiplexer server. Sources: its docs
(superlogical.com/rex/docs/llms-full.txt). `--json` works on nearly every command. Targets: `-s SESSION` (id,
label, index or a 4+ character hex suffix), `-b BLOCK` (a pane), `-w N` (a tab). Exit codes: 0 ok, 1 failed or
timeout, 2 bad flags, 3 target not found or ambiguous, 4 server unreachable, 130 interrupted.

| dch verb | rex | Notes |
|---|---|---|
| namespace | `rex server run --state-dir DIR` with `-S, --server ADDR` | no documented socket-path or namespace env var; derive a state dir from `DCH_SOCKET_DIR` and run one server per namespace (unverified: check `rex server run --help` for how to address it with `-S`) |
| `list` | `rex ls --json` -> `{"sessions":[{"session_id","label",...}]}` | name = `label`; cwd, size and status are not documented: leave them out; `activity_epoch` unverified (check `rex ls --help`) |
| `create` | `rex new NAME --cwd DIR --json -- COMMAND` (`.session_id`; also `--label TEXT`, `--keep-open`) | ARGV goes in as a command: [quote each word](#typed-input-the-quoting-caveat) unless `rex new --help` shows it execs argv |
| `attach` | none | **cannot offer**: no `attach` subcommand; clients attach through the rex app. Answer `unsupported` |
| `kill` | `rex api call ... block.close` | **cannot offer reliably**: no CLI verb and no documented session close; `block.close`'s args are not shown (unverified: check `rex api call --help`). Never `rex server stop --discard` (it wipes every session) |
| `rename` | `rex api call -s S session.set_label '{"label":"ALIAS"}'` | if `rex new NAME` sets the label (unverified), set_label also changes the name `-s` resolves: keep the alias in the shim (a file in the namespace) instead |
| `read` | `rex capture -s S -b B --trim` (`--format vt` for `--ansi`) | no cursor; full-screen programs give the visible screen |
| `send` | `rex send -s S -b B 'TEXT'` | no Enter (`--submit` adds one) |
| `keys` | `rex send-key -s S -b B KEY` | names: enter escape tab space backspace delete left right up down home end pageup pagedown f1-f12; modifiers `ctrl+`, `alt+`, `shift+`, `cmd+` |
| `status` (optional) | `rex block call -s S -b B program_status` (JSON, from OSC 7501) | idle, working, done, blocked map 1:1; `error` -> `done` (or `""`) |
| `list-follow` (optional) | `rex events -s S --json` | could back it; event shapes unverified |
| errors | exit 3 -> `no_session`; exit 4 -> `failed`; exit 2 -> `unsupported` or `failed` | |

**rex cannot offer:** attach (so no embedded terminal), a reliable kill, the cursor in `read`. `history`/`revive`
map only loosely to `program_resume_records` (per block, no cross-restart list): leave them out.

## Target: herdr

herdr (Rust agent multiplexer, Apache-2.0; docs herdr.dev/tui/docs). Talks newline-delimited JSON over a socket:
`{"id","method","params"}` -> `{"id","result"}` or `{"id","error":{"code","message"}}`; `herdr api schema --json`
prints every shape. Model: workspaces hold tabs, tabs hold panes (ids like `w1:p2`). Map one dch session to one
workspace, its label the name.

| dch verb | herdr | Notes |
|---|---|---|
| namespace | `HERDR_SOCKET_PATH` (or `HERDR_SESSION=<name>`) derived from `DCH_SOCKET_DIR` | resolution order: `--session`, `HERDR_SOCKET_PATH`, `HERDR_SESSION`, the default `~/.config/herdr/herdr.sock` |
| `list` | method `workspace.list`; `herdr pane list --workspace W` (`.result.panes[]`) | per pane: `agent_status`, optional `cwd`/`foreground_cwd`, `terminal_title`; `activity_epoch` unverified (check `herdr api schema --json`) |
| `create` | `herdr workspace create --cwd DIR --label NAME`, then `herdr pane run PANE "COMMAND"` | the command is typed input: [quote each word](#typed-input-the-quoting-caveat) |
| `attach` | `herdr --session S` on Prosper's pty | **partial**: shows the whole herdr TUI, not one session; per-pane attach from an outside pty is not documented |
| `kill` | method `workspace.close` (or `pane.close`) | error `workspace_group_close_required` -> `failed` |
| `rename` | method `workspace.rename` | params unverified: check `herdr api schema --json` |
| `read` | `herdr pane read PANE --source visible --lines N [--format ansi]` | plain text out: wrap it as `{"screen": ...}`; no cursor |
| `send` | `herdr pane send-text PANE TEXT` | no Enter, prints nothing on success |
| `keys` | `herdr pane send-keys PANE KEY...` | map `escape` -> `esc`; also enter, tab, f1..., `ctrl+h`, `alt+x`, `shift+tab` |
| `status` (optional) | `agent_status` from `pane list` | idle, working, blocked, done 1:1; `unknown` -> `""` |
| `say` (optional) | `herdr agent prompt` / method `agent.prompt`, then `agent.wait` | send a prompt and wait for idle |
| `list-follow` (optional) | socket events | method name unverified (`events_lost` is a code): leave out until checked |
| errors | `not_found` -> `no_session`; `invalid_params` -> `bad_name` or `failed`; `platform_unsupported` -> `unsupported` | |

**herdr cannot offer:** a true per-session attach (TUI-wide only), the cursor in `read`. Agent state maps 1:1, so
`status` is worth offering.

## Target: cmux

cmux (manaflow-ai/cmux, a macOS app on Ghostty; docs cmux.com/docs/api). One newline-terminated JSON request per
call, `{"id","method","params"}` -> `{"id","ok":true,"result":{...}}` (the error shape is not documented: assume
`ok:false`). Global flags: `--json`, `--window`, `--workspace ID|ref|index`, `--surface ID`, `--id-format`.
`cmux capabilities --json` lists the socket methods; `cmux ping` returns `{"pong":true}`.

**Before anything works:** the socket (`/tmp/cmux.sock`, or `CMUX_SOCKET_PATH`, or `--socket PATH`) only accepts
processes started inside cmux terminals by default. Prosper is outside cmux, so the user must set
`CMUX_SOCKET_MODE=allowAll`. Say so in your shim's `failed` message when the connection is refused.

| dch verb | cmux | Notes |
|---|---|---|
| namespace | a title prefix, e.g. `[ns:<hash of DCH_SOCKET_DIR>] NAME` | **cannot isolate by socket**: one app owns one socket. Tag every workspace title and list only your tag, so a fresh namespace lists `[]` |
| `list` | `cmux --json list-workspaces` -> `{"workspaces":[{"ref","id","index","title","selected"}]}` | name = title minus your tag; `state` always `""`; `activity_epoch` unverified |
| `create` | `cmux new-workspace`, then `rename-workspace` for the title, then `cmux send` the command and `send-key enter` | no documented command, cwd or name options; typed input: [quote each word](#typed-input-the-quoting-caveat) |
| `attach` | none | **cannot offer**: a GUI app with no pty client. Answer `unsupported` |
| `kill` | `cmux close-workspace --workspace REF` | prints `OK workspace=workspace:3` |
| `rename` | `cmux rename-workspace` | exact form unverified: check `cmux rename-workspace --help`; keep your tag in the title |
| `read` | `cmux read-screen --workspace REF [--surface REF] [--lines N]` | plain text; no ANSI flag and no cursor: `--ansi` gives plain text |
| `send` | `cmux send --workspace REF [--surface REF] "TEXT"` | no Enter |
| `keys` | `cmux send-key --workspace REF [--surface REF] KEY` | enter tab escape backspace delete up down left right; `ctrl+c` unverified |
| errors | the error shape is not documented | unverified: check what `cmux close-workspace` prints for a missing ref before mapping to `no_session` |

**cmux cannot offer:** attach (GUI only), namespace isolation by socket (use the title tag), agent state (`""`;
`set-status`/`list-status` are sidebar pills, not states), the cursor, ANSI in `read`. It needs
`CMUX_SOCKET_MODE=allowAll`.

## Typed input: the quoting caveat

rex (unless `rex new` execs its argv), herdr (`pane run`) and cmux (`send` + `enter`) start the program by typing a
command line into a shell, not by exec. The literal-argv rule then holds only if the shim quotes every ARGV word for
that shell, for example Python's `" ".join(shlex.quote(w) for w in argv)`, and prefixes `exec ` so the session ends
with the program. Unquoted, `-- /bin/sh -c 'echo a  b'` loses its spacing and `-- -kl` may become shell options.
The quoting assumes a POSIX shell in the pane; a fish or nushell default shell needs its own quoting. Typed input
also lands in the shell's history and can be lost if the shell is not yet ready: wait for the prompt (read the
screen) before sending.
