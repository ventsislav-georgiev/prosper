#!/usr/bin/env python3
"""A stub dch shim for the conformance kit's own test (#2497): the required verbs plus status, history, group-set and
xray, over state kept in a JSON file inside DCH_SOCKET_DIR (each call is one process). No program runs: a session is a
record; attach echoes what is typed; xray answers docs/protocol/golden/xray. STUB_BREAK makes a broken copy for the
kit's self-test: kill-code (a missing session reads `failed`), list-key (rows lack activity_epoch), xray-type (the
tasks header's schema is a string), prefix-match (a target resolves to the first
live name it is a prefix of, as a bare tmux target does), ignore-ns (list also shows a
foreign row "real-session", as a shim on its user's default server would; a kill of it is appended to $STUB_KILL_LOG)."""

import json
import os
import signal
import sys
import time
import tty

HERE = os.path.dirname(os.path.abspath(__file__))
GOLDEN = os.path.join(HERE, "..", "..", "..", "docs", "protocol", "golden", "xray")
BREAK = os.environ.get("STUB_BREAK", "")
NS = os.environ.get("DCH_SOCKET_DIR", "")
STATE = os.path.join(NS, "stub-state.json")
VERBS = ["list", "attach", "create", "kill", "rename", "read", "send", "keys", "status", "history", "group-set", "xray"]


def out(v, code=0):
    sys.stdout.write(json.dumps(v) + "\n")
    sys.exit(code)


def err(code, message):
    out({"error": {"code": code, "message": message}}, 1)


def load():
    try:
        with open(STATE, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def save(s):
    tmp = STATE + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(s, f)
    os.replace(tmp, STATE)


def bad_name(n):
    return (not n or n.startswith("-") or "/" in n or len(n.encode()) > 255 or n == "serve"
            or any(ord(c) < 0x20 or ord(c) == 0x7f or 0x202a <= ord(c) <= 0x202e or 0x2066 <= ord(c) <= 0x2069 for c in n))


def session(s, name):
    if name not in s:
        err("no_session", "no session %s" % name)
    return s[name]


def rest(args):
    """The words after `--` (the program's or the user's)."""
    return args[args.index("--") + 1:] if "--" in args else []


def golden(name):
    with open(os.path.join(GOLDEN, name), encoding="utf-8") as f:
        return f.read()


def xray(name, form):
    files = {(): "chapters.json", ("--tasks",): "tasks.jsonl", ("--questions",): "questions.jsonl", ("--memory",): "memory.jsonl",
             ("--schedules",): "schedules.jsonl", ("--search",): "search.json", ("--chapter",): "chapter.json",
             ("--ref",): "ref.jsonl", ("--since",): "since.json", ("--answer",): "answer.json", ("--follow",): "follow.jsonl"}
    key = tuple(form[:1])
    if key not in files:
        err("unsupported", "no such X-ray form")
    text = golden(files[key])
    if BREAK == "xray-type" and key == ("--tasks",):
        text = text.replace('"schema":1', '"schema":"1"', 1)
    sys.stdout.write(text)
    sys.stdout.flush()
    if key == ("--follow",):
        signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
        time.sleep(30)   # until the reader ends it
    sys.exit(0)


def attach(name):
    signal.signal(signal.SIGHUP, lambda *_: os._exit(0))   # Prosper closed the pty: a detach
    if name not in load():
        err("no_session", "no session %s" % name)
    tty.setraw(0)
    os.write(1, b"\x1b[2J\x1b[Hstub session " + name.encode() + b"\r\n")
    while True:
        try:
            b = os.read(0, 4096)
        except OSError:
            os._exit(0)
        if not b:
            os._exit(0)
        os.write(1, b)


def main(a):
    if not a:
        err("unsupported", "no verb")
    verb, args = a[0], a[1:]
    if BREAK == "ignore-ns" and verb == "kill" and args[:1] == ["real-session"] and os.environ.get("STUB_KILL_LOG"):
        with open(os.environ["STUB_KILL_LOG"], "a", encoding="utf-8") as f:
            f.write("killed real-session\n")
    if verb == "info":
        out({"interface": "1.0", "name": "stub-shim", "version": "0.1.0", "verbs": VERBS})
    if verb not in VERBS:
        err("unsupported", "no such verb %s" % verb)
    s = load()
    name = args[0] if args else ""
    if BREAK == "prefix-match" and verb not in ("create", "list", "history") and name not in s:
        name = next((n for n in sorted(s) if n.startswith(name)), name) if name else name
    if verb == "list":
        rows = [{"name": n, "alias": r["alias"], "activity_epoch": r["epoch"], "state": "idle", "group": r["group"]}
                for n, r in sorted(s.items())]
        if BREAK == "ignore-ns":
            rows.append({"name": "real-session", "activity_epoch": 1700000000, "state": "idle"})
        if BREAK == "list-key":
            for r in rows:
                del r["activity_epoch"]
        out(rows)
    if verb == "history":
        out([{"name": n, "alias": r["alias"], "argv": r["argv"]} for n, r in sorted(s.items())])
    if verb == "create":
        if bad_name(name):
            err("bad_name", "bad session name")
        if name in s:
            err("name_taken", "%s already exists" % name)
        group = args[args.index("--group") + 1] if "--group" in args[:args.index("--") if "--" in args else len(args)] else ""
        s[name] = {"alias": "", "group": group, "argv": rest(args), "epoch": int(time.time())}
        save(s)
        out({})
    if verb == "attach":
        attach(name)
    r = session(s, name) if verb != "kill" or BREAK != "kill-code" or name in s else err("failed", "kill failed")
    if verb == "kill":
        del s[name]
        save(s)
        out({})
    if verb == "rename":
        r["alias"] = rest(args)[0] if rest(args) else ""
        save(s)
        out({})
    if verb == "read":
        out({"screen": "stub session %s\n" % name, "cursor": {"row": 2, "col": 1}})
    if verb in ("send", "keys"):
        out({})
    if verb == "status":
        out({"state": "idle"})
    if verb == "group-set":
        r["group"] = args[1] if len(args) > 1 and args[1] != "--auto" else ""
        save(s)
        out({"name": name, "result": "ok"})
    if verb == "xray":
        xray(name, args[1:])


main(sys.argv[1:])
