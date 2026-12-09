#!/usr/bin/env python3
"""Conformance check for a dch shim (docs/session-backend.md, interface 1.0).

    python3 -B scripts/dch-shim-conformance/check.py SHIM_PATH [--verbose] [--only VERB...] [--timeout S]

Runs the shim with the argv Prosper sends (argv.json, held to Prosper's Swift builders by
SessionBackendConformanceTests) inside a temp namespace it creates and removes: DCH_SOCKET_DIR, XDG_STATE_HOME,
XDG_CONFIG_HOME, XDG_RUNTIME_DIR, DCH_CONFIG and HOME all point under one temp folder, so no real session is
listed, created or killed. Every call is bounded (--timeout, default 10 s; say 75 s) and killed by its own pid past
it. One line per check (PASS, FAIL or SKIP with the reason), then a summary. Exit 0 only when no check failed.
Standard library only.
"""

import argparse
import fcntl
import json
import os
import re
import select
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time

HERE = os.path.dirname(os.path.abspath(__file__))
GOLDEN = os.path.join(HERE, "..", "..", "docs", "protocol", "golden", "xray")
ERROR_CODES = {"no_session", "bad_name", "name_taken", "no_mirror", "not_reading", "unsupported", "failed"}
REQUIRED = ["list", "attach", "create", "kill", "rename", "read", "send", "keys"]
OPTIONAL = ["status", "say", "list-follow", "history", "revive", "stop", "restart", "pin", "unpin", "forget", "group-set",
            "stop-shell", "view-agent", "passive", "active", "config-set", "xray"]
GROUPS = ["info"] + REQUIRED + OPTIONAL
STATES = {"working", "idle", "blocked", "done", ""}
CONFIG_KEYS = {"auto_allow", "sidekick_pattern", "group", "group_color"}
RESULTS = {"ok", "failed", "interrupted", "skipped"}
HOT_BOUND = 4.0   # list and read: Prosper's island bound (docs "Timing Prosper relies on")
MAIN, QA, ACT, LITERAL = "api", "api-qa", "api-b", "api-c"
SEMI = MAIN + ";"   # a kit-made twin of MAIN whose name ends in tmux's command separator
PREFIX = MAIN[:-1]   # "ap": a strict prefix of MAIN, never created


def load_json(name, base=HERE):
    with open(os.path.join(base, name), encoding="utf-8") as f:
        return json.load(f)


ARGV = load_json("argv.json")["argv"]


class Abort(Exception):
    """The shim does not keep the kit's namespace apart: stop before any create, rename or kill."""


class Result:
    def __init__(self, status, out, err, elapsed, timed_out):
        self.status, self.out, self.err, self.elapsed, self.timed_out = status, out, err, elapsed, timed_out

    def value(self):
        """stdout as one JSON value, or None."""
        try:
            return json.loads(self.out.decode("utf-8"))
        except (UnicodeDecodeError, ValueError):
            return None

    def error(self):
        """(code, message) when this is interface 1.0's error object, else None."""
        v = self.value()
        if isinstance(v, dict) and isinstance(v.get("error"), dict):
            e = v["error"]
            return (e.get("code"), e.get("message"))
        return None

    def brief(self):
        if self.timed_out:
            return "no answer in time (killed)"
        text = self.out.decode("utf-8", "replace").strip().replace("\n", "\\n")
        return "exit %d: %s" % (self.status, (text[:160] + "...") if len(text) > 160 else (text or "(no stdout)"))


class Kit:
    def __init__(self, shim, verbose, only, timeout):
        self.shim, self.verbose, self.only, self.timeout = shim, verbose, set(only or []), timeout
        self.lines, self.verbs, self.config_keys, self.created = [], set(), set(), set()
        self.root = tempfile.mkdtemp(prefix="dch-shim-conformance-")
        self.ns, self.ns2 = self.mk("ns"), self.mk("ns2")
        env = {k: v for k, v in os.environ.items()
               if k not in ("DCH_SESSION", "CLAUDECODE", "DCH_SOCKET_DIR") and not k.startswith("CLAUDE_CODE_")}
        env.update({"HOME": self.mk("home"), "XDG_STATE_HOME": self.mk("state"), "XDG_CONFIG_HOME": self.mk("config"),
                    "XDG_RUNTIME_DIR": self.mk("runtime"), "DCH_CONFIG": os.path.join(self.root, "config", "dch-config"),
                    "TERM": "xterm-256color", "COLORTERM": env.get("COLORTERM", "truecolor")})
        self.env = env

    def mk(self, name):
        p = os.path.join(self.root, name)
        os.makedirs(p, mode=0o700)
        return p

    # ---- running the shim

    def argv(self, key, name=MAIN, pid=None):
        return [name if w == "NAME" else str(pid if pid is not None else os.getpid()) if w == "PID" else w for w in ARGV[key]]

    def run(self, args, ns=None, stdin=b"", timeout=None):
        env = dict(self.env, DCH_SOCKET_DIR=ns or self.ns)
        t0 = time.monotonic()
        p = subprocess.Popen([self.shim] + args, env=env, cwd=self.root, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, start_new_session=True)
        try:
            out, err = p.communicate(stdin, timeout=timeout or self.timeout)
            timed_out = False
        except subprocess.TimeoutExpired:
            p.kill()   # its own pid, as Prosper's bound does
            out, err = p.communicate()
            timed_out = True
        r = Result(p.returncode, out, err, time.monotonic() - t0, timed_out)
        if args[:1] == ["create"] and len(args) > 1 and r.status == 0 and (ns or self.ns) == self.ns:
            self.created.add(args[1])   # cleanup kills these names only, never a row it did not make
        if self.verbose:
            print("      $ %s %s -> %s (%.2f s)" % (os.path.basename(self.shim), " ".join(json.dumps(a) for a in args),
                                                   r.brief(), r.elapsed))
        return r

    # ---- reporting

    def wants(self, group):
        return not self.only or group in self.only

    def report(self, word, check, reason=""):
        line = "%-4s  %-28s %s" % (word, check, reason)
        self.lines.append((word, check))
        print(line.rstrip(), flush=True)

    def ok(self, check, reason=""):
        self.report("PASS", check, reason)

    def fail(self, check, reason):
        self.report("FAIL", check, reason)

    def skip(self, check, reason):
        self.report("SKIP", check, reason)

    def offered(self, verb):
        return verb in REQUIRED or verb in self.verbs

    # ---- shapes

    def is_error(self, r, codes):
        e = r.error()
        return not r.timed_out and r.status == 1 and e is not None and e[0] in codes and isinstance(e[1], str)

    def expect_error(self, check, r, codes, what):
        if self.is_error(r, codes):
            self.ok(check, what)
        else:
            self.fail(check, "%s: want exit 1 with {\"error\":{\"code\":%s,\"message\":...}}, got %s"
                      % (what, "|".join(sorted(codes)), r.brief()))

    def expect_object(self, check, r, what):
        """exit 0 and one JSON object on stdout ({} for most verbs)."""
        v = r.value()
        if not r.timed_out and r.status == 0 and isinstance(v, dict):
            self.ok(check, what)
            return v
        self.fail(check, "%s: want exit 0 with one JSON object, got %s" % (what, r.brief()))
        return None

    def rows(self, ns=None):
        r = self.run(self.argv("list"), ns=ns)
        v = r.value()
        return v if r.status == 0 and isinstance(v, list) else None

    def row(self, name, ns=None, wait=0.0):
        end = time.monotonic() + wait
        while True:
            rows = self.rows(ns) or []
            hit = next((x for x in rows if isinstance(x, dict) and x.get("name") == name), None)
            if hit is not None or time.monotonic() >= end:
                return hit
            time.sleep(0.2)

    @staticmethod
    def row_problems(x):
        """A list row against docs "list": required name, activity_epoch, state; optional keys typed and bounded."""
        if not isinstance(x, dict):
            return ["a row that is not an object"]
        p = []
        if not isinstance(x.get("name"), str) or not x.get("name"):
            p.append("name: want a non-empty string")
        ep = x.get("activity_epoch")
        if not isinstance(ep, int) or isinstance(ep, bool) or ep < 0:
            p.append("activity_epoch: want an int (seconds since 1970)")
        if x.get("state") not in STATES:
            p.append("state: want one of working, idle, blocked, done or \"\", got %s" % json.dumps(x.get("state")))
        for k in ("alias", "harness", "version", "cwd", "group", "claude_session_id", "transcript_path"):
            if k in x and x[k] is not None and not isinstance(x[k], str):
                p.append("%s: want a string" % k)
        for k in ("cols", "rows"):
            if k in x and not (isinstance(x[k], int) and not isinstance(x[k], bool) and 1 <= x[k] <= 65535):
                p.append("%s: want an int 1-65535" % k)
        if "agents" in x and not (isinstance(x["agents"], int) and not isinstance(x["agents"], bool) and 0 <= x["agents"] <= 9999):
            p.append("agents: want an int 0-9999")
        if "harness" in x and isinstance(x["harness"], str) and len(x["harness"].encode()) > 24573:
            p.append("harness: over 24573 bytes")
        return p

    def action_lines(self, check, r, what):
        """docs "Action output": one JSON object per line, each {name, phase} progress, {name, result} final, or the
        error object; a refusal is exit 1 with the error object."""
        if r.timed_out:
            return self.fail(check, "%s: no answer in time" % what)
        lines = [l for l in r.out.decode("utf-8", "replace").split("\n") if l.strip()]
        if not lines:
            return self.fail(check, "%s: no action line (exit %d)" % (what, r.status))
        final, errored = False, False
        for l in lines:
            try:
                o = json.loads(l)
            except ValueError:
                return self.fail(check, "%s: a line that is not JSON: %s" % (what, l[:120]))
            if isinstance(o, dict) and isinstance(o.get("error"), dict):
                if o["error"].get("code") not in ERROR_CODES:
                    return self.fail(check, "%s: error code off the fixed list: %s" % (what, l[:120]))
                errored = True
                continue
            if not isinstance(o, dict) or not isinstance(o.get("name"), str):
                return self.fail(check, "%s: a line without a string name: %s" % (what, l[:120]))
            if "phase" in o:
                if not isinstance(o["phase"], str):
                    return self.fail(check, "%s: phase not a string: %s" % (what, l[:120]))
            elif o.get("result") in RESULTS:
                final = True
            else:
                return self.fail(check, "%s: a line with neither phase nor a result of ok|failed|interrupted|skipped: %s"
                                 % (what, l[:120]))
        if r.status == 0 and not final:
            return self.fail(check, "%s: exit 0 without a final {name, result} line" % what)
        if r.status != 0 and not errored and not final:
            return self.fail(check, "%s: exit %d without the error object" % (what, r.status))
        self.ok(check, what + ("" if r.status == 0 else " (refused with the error object)"))

    # ---- the checks, in order

    def check_info(self):
        r = self.run(self.argv("info"))
        v, probs = r.value(), []
        if r.status != 0 or not isinstance(v, dict):
            probs.append("want exit 0 with one JSON object, got %s" % r.brief())
            v = {}
        else:
            iface = v.get("interface")
            if not (isinstance(iface, str) and re.fullmatch(r"[0-9]{1,4}\.[0-9]{1,4}", iface)):
                probs.append("interface: want \"<major>.<minor>\", got %s" % json.dumps(iface))
            elif iface.split(".")[0] != "1":
                probs.append("interface: major %s, this kit checks interface 1" % iface.split(".")[0])
            if not isinstance(v.get("name"), str) or not v.get("name"):
                probs.append("name: want a non-empty string")
            if "version" in v and not isinstance(v["version"], str):
                probs.append("version: want a string")
            verbs = v.get("verbs")
            if not (isinstance(verbs, list) and all(isinstance(x, str) for x in verbs)):
                probs.append("verbs: want an array of strings")
            else:
                self.verbs = set(verbs)
            keys = v.get("config_keys", [])
            if not (isinstance(keys, list) and all(isinstance(x, str) for x in keys)):
                probs.append("config_keys: want an array of strings")
            else:
                self.config_keys = set(keys)
                odd = sorted(self.config_keys - CONFIG_KEYS)
                if odd:
                    probs.append("config_keys: not interface 1.0 keys: %s" % ", ".join(odd))
            if "compat_dch" in v and not (isinstance(v["compat_dch"], str) and re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", v["compat_dch"])):
                probs.append("compat_dch: want \"X.Y.Z\"")
        if self.wants("info"):
            if probs:
                self.fail("info", "; ".join(probs) + " (Prosper then offers the required verbs only)")
            else:
                self.ok("info", "interface %s, %s %s, optional verbs: %s" % (
                    v["interface"], v["name"], v.get("version", ""), ", ".join(sorted(self.verbs - set(REQUIRED))) or "none"))
            self.expect_error("info.unknown-verb", self.run(["conformance-no-such-verb"]), {"unsupported"},
                              "an unknown verb")

    def check_list_create(self):
        # #2497 r1 F1: a shim that ignores DCH_SOCKET_DIR lists its user's real sessions here. Nothing is created,
        # renamed or killed then: the run stops with one setup FAIL (main) before any write.
        r = self.run(self.argv("list"))
        v = r.value()
        if not (r.status == 0 and v == []):
            raise Abort("list in a fresh namespace returned %s" % r.brief())
        if self.wants("list"):
            self.ok("list.empty", "[] in a fresh namespace (%.2f s)" % r.elapsed)
            if r.elapsed > HOT_BOUND:
                self.fail("list.timing", "%.2f s, over Prosper's %.0f s bound" % (r.elapsed, HOT_BOUND))
        made = self.run(self.argv("create", MAIN))
        if self.wants("create"):
            self.expect_object("create", made, "create %s -- /bin/cat" % MAIN)
        hit = self.row(MAIN, wait=2.0)
        other = self.rows(self.ns2)
        if other != []:   # F1: the kit's own MAIN (or anything) in another namespace: stop before more writes
            raise Abort("list in a second fresh namespace returned %s" % (json.dumps(other)[:160] if other is not None else "no array"))
        if self.wants("create") or self.wants("list"):
            if hit is None:
                self.fail("create.listed", "%s is not in list within 2 s of create" % MAIN)
            else:
                probs = self.row_problems(hit)
                (self.fail if probs else self.ok)("list.row", "; ".join(probs) or "name, activity_epoch, state and typed optional keys")
            self.ok("list.namespace", "another DCH_SOCKET_DIR lists nothing")
        if not self.wants("create"):
            return hit is not None
        self.expect_error("create.name-taken", self.run(self.argv("create", MAIN)), {"name_taken"}, "create of a live name")
        for label, name, codes in [("leading -", "-lead", {"bad_name", "unsupported"}), ("a /", "api/qa", {"bad_name"}),
                                   ("a bidi code point", "api\u202eqa", {"bad_name"}), ("a control code", "api\x01qa", {"bad_name"}),
                                   ("256 bytes", "a" * 256, {"bad_name"}), ("the word serve", "serve", {"bad_name"})]:
            r = self.run(self.argv("create", name))
            self.expect_error("create.bad-name", r, codes, "a name with %s" % label)
            if r.status == 0:
                self.run(self.argv("kill", name))
        r = self.run(self.argv("create-group", QA))
        self.expect_object("create.group", r, "create %s --group conformance -- /bin/cat" % QA)
        row = self.row(QA, wait=2.0)
        if row is not None and "group" in row and row["group"] != "conformance":
            self.fail("create.group", "list's group for %s: want \"conformance\", got %s" % (QA, json.dumps(row["group"])))
        r = self.run(["create", LITERAL, "--", "-kl"])
        alive = [n for n in (MAIN, QA) if self.row(n) is not None]
        if alive == [MAIN, QA]:
            self.ok("create.literal-argv", "`-- -kl` is the program's words: nothing else was killed")
        else:
            self.fail("create.literal-argv", "after create %s -- -kl, list lost %s" % (LITERAL, ", ".join(sorted({MAIN, QA} - set(alive)))))
        if r.status == 0:
            self.run(self.argv("kill", LITERAL))
        return hit is not None

    def check_read(self):
        for key, label in (("read", "read"), ("read-ansi", "read --ansi")):
            r = self.run(self.argv(key))
            v = r.value()
            if self.is_error(r, {"no_mirror"}):
                self.ok(key, "%s: no_mirror (this session keeps no screen)" % label)
            elif r.status == 0 and isinstance(v, dict) and isinstance(v.get("screen"), str):
                c = v.get("cursor")
                good = c is None or (isinstance(c, dict) and all(isinstance(c.get(k), int) and not isinstance(c.get(k), bool)
                                                                and c.get(k) >= 1 for k in ("row", "col")))
                if good:
                    self.ok(key, "%s: screen%s (%.2f s)" % (label, " and cursor" if c else "", r.elapsed))
                else:
                    self.fail(key, "%s: cursor wants {\"row\": int >= 1, \"col\": int >= 1}, got %s" % (label, json.dumps(c)))
            else:
                self.fail(key, "%s: want {\"screen\": TEXT, \"cursor\": {...}} or no_mirror, got %s" % (label, r.brief()))
            if r.elapsed > HOT_BOUND:
                self.fail("read.timing", "%s took %.2f s, over Prosper's %.0f s bound" % (label, r.elapsed, HOT_BOUND))
        self.expect_error("read.no-session", self.run(self.argv("read", "api-none")), ERROR_CODES, "read of a missing session")

    def check_send_keys(self):
        if self.wants("send"):
            r = self.run(self.argv("send"))
            if self.is_error(r, {"not_reading"}):
                self.ok("send", "not_reading (counted as not delivered)")
            else:
                self.expect_object("send", r, "send %s -- conformance-ping" % MAIN)
        if self.wants("keys"):
            self.expect_object("keys", self.run(self.argv("keys")), "keys %s enter" % MAIN)
        if self.wants("send"):
            self.check_send_semicolon()

    def check_send_semicolon(self):
        """#2498 r3: send text ending in `;` (and in `\\;`) arrives whole. tmux, for one, reads a word ending in `;` as
        its command separator. Checked through read only when read shows what send typed (the ordinary send's
        conformance-ping); a shim whose screen does not echo input SKIPs."""
        want = "semi-a; semi-b\\;"
        for text in ("semi-a;", " semi-b\\;"):
            self.run(["send", MAIN, "--", text])
        end, screen = time.monotonic() + 2.0, ""
        while True:
            v = self.run(self.argv("read")).value()
            screen = v.get("screen") if isinstance(v, dict) and isinstance(v.get("screen"), str) else ""
            if want in screen or time.monotonic() >= end:
                break
            time.sleep(0.2)
        if want in screen:
            self.ok("send.semicolon", "send text ending in ; and \\; reads back whole")
        elif "conformance-ping" not in screen:
            self.skip("send.semicolon", "read does not show sent text: a person checks that `send -- 'ab;'` types ab;")
        else:
            self.fail("send.semicolon", "sent %s, read shows %s" % (json.dumps(want),
                      json.dumps(next((l for l in screen.split("\n") if "semi-" in l), "no semi- line"))))

    def check_rename(self):
        for key, alias in (("rename", "Conformance alias"), ("rename-flag", "--force"), ("rename-clear", "")):
            if self.expect_object(key, self.run(self.argv(key)), "rename %s -- %s" % (MAIN, json.dumps(alias))) is None:
                continue
            row = self.row(MAIN) or {}
            if "alias" in row and row["alias"] != alias:
                self.fail(key, "list's alias: want %s, got %s" % (json.dumps(alias), json.dumps(row["alias"])))
        self.expect_error("rename.no-session", self.run(self.argv("rename", "api-none")), {"no_session"}, "rename of a missing session")

    def check_attach(self):
        """A client on a pty this kit opens: first bytes, typed bytes come back, a resize, then closing the pty is a
        detach (exit 0, the session still listed). Headless and bounded."""
        master, slave = os.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
        env = dict(self.env, DCH_SOCKET_DIR=self.ns)

        def ctty():
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)

        p = subprocess.Popen([self.shim] + self.argv("attach"), env=env, cwd=self.root, stdin=slave, stdout=slave,
                             stderr=slave, start_new_session=True, preexec_fn=ctty, close_fds=True)
        os.close(slave)
        seen = bytearray()

        def pump(until, want=None):
            end = time.monotonic() + until
            while time.monotonic() < end:
                ready, _, _ = select.select([master], [], [], 0.1)
                if ready:
                    try:
                        chunk = os.read(master, 65536)
                    except OSError:
                        return False
                    if not chunk:
                        return False
                    seen.extend(chunk)
                    if want is None or want in seen:
                        return True
            return False

        try:
            if pump(3.0):
                self.ok("attach.first-bytes", "screen bytes within 3 s")
            else:
                self.fail("attach.first-bytes", "no screen bytes within 3 s of attach")
            del seen[:]
            os.write(master, b"conformance-echo\r")
            if pump(5.0, b"conformance-echo"):
                self.ok("attach.echo", "typed bytes reach the session and come back")
            else:
                self.fail("attach.echo", "typed bytes did not come back within 5 s")
            fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))
            os.kill(p.pid, signal.SIGWINCH) if p.poll() is None else None
            end, row = time.monotonic() + 3.0, None
            while time.monotonic() < end:
                pump(0.2)
                row = self.row(MAIN) or {}
                if "cols" not in row or (row.get("cols"), row.get("rows")) == (100, 30):
                    break
            if "cols" not in (row or {}):
                self.skip("attach.resize", "list has no cols/rows: a person checks that a resize redraws at the new size")
            elif (row.get("cols"), row.get("rows")) == (100, 30):
                self.ok("attach.resize", "list reads 100x30 after TIOCSWINSZ")
            else:
                self.fail("attach.resize", "list reads %sx%s after a 100x30 resize" % (row.get("cols"), row.get("rows")))
        finally:
            os.close(master)
            try:
                status = p.wait(timeout=5)
            except subprocess.TimeoutExpired:
                p.kill()
                p.wait()
                status = None
        if status == 0 and self.row(MAIN) is not None:
            self.ok("attach.detach", "closing the pty: exit 0, the session lives on")
        elif status is None:
            self.fail("attach.detach", "the client did not exit within 5 s of its pty closing (killed)")
        else:
            self.fail("attach.detach", "closing the pty: want exit 0 with the session still listed, got exit %s%s"
                      % (status, "" if self.row(MAIN) is not None else " and the session gone"))

    def check_prefix(self):
        """#2498: a target matches the whole name. PREFIX is a strict prefix of MAIN that no create made (never in
        self.created, so cleanup never kills it), asked while MAIN is the only kit row it prefixes (a resolver that
        prefix-matches only a unique name, as tmux does, would refuse an ambiguous one and pass). A shim that resolves
        it to MAIN fails here, and MAIN is made again so the later checks still run."""
        self.expect_error("read.prefix", self.run(self.argv("read", PREFIX)), {"no_session"},
                          "read %s while %s lives" % (PREFIX, MAIN))
        r = self.run(self.argv("kill", PREFIX))
        if self.row(MAIN) is None:
            self.fail("kill.prefix", "kill %s killed %s (targets must match the whole name)" % (PREFIX, MAIN))
            self.run(self.argv("create", MAIN))
            self.row(MAIN, wait=2.0)
        else:
            self.expect_error("kill.prefix", r, {"no_session"}, "kill %s while %s lives" % (PREFIX, MAIN))

    def check_name_semicolon(self):
        """A NAME ending in `;` is a name like any other (tmux reads a word ending in `;` as its command separator, so
        an unescaped target `api;` means `api` plus an empty command). Kit-made SEMI (in self.created through run, so
        cleanup kills only it) lives beside MAIN: list shows both, read and send answer, kill removes only SEMI. A shim
        that refuses `;` in a name (bad_name) SKIPs: that is its right."""
        r = self.run(self.argv("create", SEMI))
        if self.is_error(r, {"bad_name"}):
            return self.skip("name.semicolon", "the shim refuses a name ending in ; (bad_name)")
        if r.status != 0 or self.row(SEMI, wait=2.0) is None:
            return self.fail("name.semicolon", "create %s: want it listed within 2 s, got %s" % (SEMI, r.brief()))
        problems = []
        if self.row(MAIN) is None:
            problems.append("%s left list when %s was created" % (MAIN, SEMI))
        rd = self.run(self.argv("read", SEMI))
        if rd.status != 0 and not self.is_error(rd, {"no_mirror"}):
            problems.append("read %s: %s" % (SEMI, rd.brief()))
        sd = self.run(["send", SEMI, "--", "semi-name"])
        if sd.status != 0 and not self.is_error(sd, {"not_reading"}):
            problems.append("send %s: %s" % (SEMI, sd.brief()))
        k = self.run(self.argv("kill", SEMI))
        if k.status != 0:
            problems.append("kill %s: %s" % (SEMI, k.brief()))
        end = time.monotonic() + 2.0
        while self.row(SEMI) is not None and time.monotonic() < end:
            time.sleep(0.2)
        if self.row(SEMI) is not None:
            problems.append("%s still listed after kill" % SEMI)
        if self.row(MAIN) is None:
            problems.append("kill %s killed %s" % (SEMI, MAIN))
            self.run(self.argv("create", MAIN))   # so the later checks still run
            self.row(MAIN, wait=2.0)
        if problems:
            self.fail("name.semicolon", "; ".join(problems))
        else:
            self.ok("name.semicolon", "%s created, read, sent to and killed beside %s, which stayed listed" % (SEMI, MAIN))

    def check_kill(self):
        if self.row(QA) is None:
            self.run(self.argv("create", QA))
        self.expect_object("kill", self.run(self.argv("kill", QA)), "kill %s" % QA)
        end = time.monotonic() + 2.0
        while self.row(QA) is not None and time.monotonic() < end:
            time.sleep(0.2)
        if self.row(QA) is None and self.row(MAIN) is not None:
            self.ok("kill.listed", "%s left list, %s stayed" % (QA, MAIN))
        else:
            self.fail("kill.listed", "after kill %s: want it gone and %s still listed" % (QA, MAIN))
        self.expect_error("kill.no-session", self.run(self.argv("kill", QA)), {"no_session"}, "kill of a missing session")
        self.check_prefix()   # after QA is gone: with api-qa live, "ap" is ambiguous and tmux-like resolvers refuse it
        self.check_name_semicolon()

    def check_optional(self):
        for verb in ["status", "say", "list-follow"]:
            if not self.wants(verb):
                continue
            if verb not in self.verbs:
                self.skip(verb, "not in info's verbs")
            elif verb == "status":
                r = self.run(self.argv("status"))
                v = r.value()
                if r.status == 0 and isinstance(v, dict) and v.get("state") in STATES:
                    self.ok("status", "state %s" % json.dumps(v["state"]))
                else:
                    self.fail("status", "want {\"state\": working|idle|blocked|done|\"\"}, got %s" % r.brief())
            elif verb == "say":
                r = self.run(self.argv("say"), timeout=75)
                v = r.value()
                (self.ok if r.status == 0 and isinstance(v, dict) else self.fail)(
                    "say", "one JSON object within 70 s" if r.status == 0 and isinstance(v, dict) else "want one JSON object, got %s" % r.brief())
            else:
                lines = self.stream(self.argv("list-follow"), first_only=True)
                first = lines[0] if lines else None
                if isinstance(first, list) and not any(self.row_problems(x) for x in first):
                    self.ok("list-follow", "first line is list's array")
                else:
                    self.fail("list-follow", "want list's array as the first line within 5 s, got %s" % json.dumps(first)[:160])
        self.check_actions()
        if self.wants("xray"):
            if "xray" in self.verbs:
                self.check_xray()
            else:
                self.skip("xray", "not in info's verbs")

    def check_actions(self):
        def gate(verb):
            if not self.wants(verb):
                return False
            if verb not in self.verbs:
                self.skip(verb, "not in info's verbs")
                return False
            return True

        if gate("history"):
            r = self.run(self.argv("history"))
            v = r.value()
            bad = None if isinstance(v, list) else "want an array"
            for rec in v if isinstance(v, list) else []:
                if not isinstance(rec, dict) or not isinstance(rec.get("name"), str):
                    bad = "a record without a string name"
                    break
            (self.fail if r.status != 0 or bad else self.ok)("history", "%s, got %s" % (bad, r.brief()) if r.status != 0 or bad
                                                            else "%d record(s)" % len(v))
        if any(v in self.verbs for v in ("group-set", "pin", "unpin", "stop", "revive", "restart", "forget")):
            self.run(self.argv("create", ACT))
        for verb in ("group-set", "pin", "unpin", "stop", "revive", "restart"):
            if gate(verb):
                self.action_lines(verb, self.run(self.argv(verb, ACT)), " ".join(self.argv(verb, ACT)))
        if gate("forget"):
            self.run(self.argv("kill", ACT))
            self.action_lines("forget", self.run(self.argv("forget", ACT)), " ".join(self.argv("forget", ACT)))
        if gate("stop-shell"):
            r = self.run(self.argv("stop-shell"))
            v = r.value()
            if self.is_error(r, ERROR_CODES) or (r.status == 0 and isinstance(v, dict) and isinstance(v.get("name"), str)
                                                 and v.get("result") in ("ok", "failed")):
                self.ok("stop-shell", "{name, id, result, reason} or the error object")
            else:
                self.fail("stop-shell", "want {\"name\",\"id\",\"result\":\"ok\"|\"failed\",\"reason\"}, got %s" % r.brief())
        if gate("view-agent"):
            r = self.run(self.argv("view-agent"))
            v = r.value()
            if self.is_error(r, ERROR_CODES) or (r.status == 0 and isinstance(v, dict) and isinstance(v.get("name"), str)
                                                 and v.get("result") in ("switched", "already_main", "refused")):
                self.ok("view-agent", "{name, result} or the error object")
            else:
                self.fail("view-agent", "want {\"name\",\"result\":\"switched\"|\"already_main\"|\"refused\"}, got %s" % r.brief())
        for verb in ("passive", "active"):
            if gate(verb):
                if ({"passive", "active"} - self.verbs):
                    self.fail(verb, "passive and active must both be listed")
                    continue
                r = self.run(self.argv(verb))
                if self.is_error(r, ERROR_CODES):
                    self.ok(verb, "refused with the error object (no client of that pid)")
                else:
                    self.expect_object(verb, r, " ".join(self.argv(verb)))
        if gate("config-set"):
            if not self.config_keys:
                self.skip("config-set", "info lists no config_keys: Prosper never sends config-set")
            values = {"auto_allow": ["false"], "sidekick_pattern": ["^conformance$"], "group": [], "group_color": []}
            for key in sorted(self.config_keys & CONFIG_KEYS):
                self.expect_object("config-set", self.run(["config-set", key, "--"] + values[key]), "config-set %s" % key)

    # ---- X-ray: the answers against docs/protocol/golden/xray (keys and JSON types, never values)

    def stream(self, args, first_only=False, cap=5.0, idle=1.0):
        """A streaming verb's JSON lines until it idles (or the first line), then SIGTERM to its own pid."""
        env = dict(self.env, DCH_SOCKET_DIR=self.ns)
        p = subprocess.Popen([self.shim] + args, env=env, cwd=self.root, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                             stderr=subprocess.DEVNULL, start_new_session=True)
        buf, out, end, last = b"", [], time.monotonic() + cap, None
        fd = p.stdout.fileno()
        try:
            while time.monotonic() < end:
                if last is not None and time.monotonic() - last > idle:
                    break
                ready, _, _ = select.select([fd], [], [], 0.1)
                if not ready:
                    continue
                chunk = os.read(fd, 65536)
                if not chunk:
                    break
                buf += chunk
                while b"\n" in buf:
                    line, buf = buf.split(b"\n", 1)
                    if line.strip():
                        try:
                            out.append(json.loads(line))
                        except ValueError:
                            out.append(ValueError(line[:120]))
                        last = time.monotonic()
                if first_only and out:
                    break
        finally:
            if p.poll() is None:
                p.terminate()
                try:
                    p.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    p.kill()
                    p.wait()
            p.stdout.close()
        if self.verbose:
            print("      $ %s %s -> %d lines" % (os.path.basename(self.shim), " ".join(args), len(out)))
        return out

    @staticmethod
    def jtype(v):
        if v is None:
            return "null"
        if isinstance(v, bool):
            return "bool"
        if isinstance(v, (int, float)):
            return "number"
        return {str: "string", list: "array", dict: "object"}.get(type(v), "?")

    def shape(self, golden, got, path, errs):
        """Every key the golden has that the answer has too carries the golden's JSON type (null on either side: absent)."""
        if golden is None or got is None:
            return
        tg, to = self.jtype(golden), self.jtype(got)
        if tg != to:
            errs.append("%s: %s where the golden has %s" % (path or "the answer", to, tg))
        elif tg == "object":
            for k, g in golden.items():
                if k in got:
                    self.shape(g, got[k], "%s.%s" % (path, k) if path else k, errs)
        elif tg == "array" and golden:
            for i, item in enumerate(got[:50]):
                self.shape(golden[0], item, "%s[%d]" % (path, i), errs)

    def shape_lines(self, golden, got):
        errs, unknown = [], 0
        for n, o in enumerate(got):
            if not isinstance(o, dict):
                errs.append("line %d is not a JSON object" % (n + 1))
                continue
            best = max(golden, key=lambda g: len(set(g) & set(o)) + (0.5 if set(g) - {"schema"} & set(o) else 0))
            if not set(best) & set(o):
                unknown += 1
                continue
            self.shape(best, o, "line %d" % (n + 1), errs)
        return errs, unknown

    def check_xray(self):
        forms = load_json("forms.json", GOLDEN)["forms"]
        found = {"ANCHOR": None, "QID": None}
        for f in forms:
            check = "xray." + f["form"]
            path = os.path.join(GOLDEN, f["file"])
            with open(path, encoding="utf-8") as fh:
                golden = [json.loads(l) for l in fh if l.strip()] if f["lines"] else json.load(fh)
            args = []
            for w in f["args"]:
                args.append(MAIN if w == "NAME" else found.get(w, w) if w in found else w)
            if None in args:
                self.skip(check, "no %s to ask with (the earlier answers named none)" % [w for w in f["args"] if w in found][0])
                continue
            argv = ["xray", MAIN] + args
            if f["form"] == "follow":
                got = self.stream(argv)
                bad = [o for o in got if isinstance(o, ValueError)]
                if bad:
                    self.fail(check, "a line that is not JSON: %s" % bad[0])
                    continue
                if len(got) == 1 and isinstance(got[0], dict) and isinstance(got[0].get("error"), dict):
                    self.skip(check, "answered an error (%s): nothing to shape-check" % got[0]["error"].get("code"))
                    continue
            else:
                r = self.run(argv, stdin=b"conformance answer\n" if "-" in args else b"")
                if self.is_error(r, ERROR_CODES):
                    self.skip(check, "answered %s: %s" % (r.error()[0], "the shim does not take this form"
                                                          if r.error()[0] == "unsupported" else "nothing to shape-check"))
                    continue
                if r.status != 0 or r.timed_out:
                    self.fail(check, "want exit 0 with JSON or exit 1 with the error object, got %s" % r.brief())
                    continue
                if f["lines"]:
                    try:
                        got = [json.loads(l) for l in r.out.decode("utf-8").split("\n") if l.strip()]
                    except (UnicodeDecodeError, ValueError):
                        self.fail(check, "want JSON lines, got %s" % r.brief())
                        continue
                else:
                    got = r.value()
                    if f["form"] == "answer" and got is None:   # the first line is the result (XrayAnswerResult.parse)
                        try:
                            got = json.loads(r.out.decode("utf-8").split("\n")[0])
                        except (UnicodeDecodeError, ValueError):
                            got = None
                    if not isinstance(got, dict):
                        self.fail(check, "want one JSON object, got %s" % r.brief())
                        continue
            if f["lines"]:
                errs, unknown = self.shape_lines(golden, got)
                keys = set().union(*[set(o) for o in got if isinstance(o, dict)]) if got else set()
            else:
                errs, unknown = [], 0
                self.shape(golden, got, "", errs)
                keys = set(got)
            missing = [k for k in f["required"] if k not in keys]
            if missing:
                errs.append("missing %s" % ", ".join(missing))
            if errs:
                self.fail(check, "against %s: %s" % (f["file"], "; ".join(errs[:4])))
            else:
                self.ok(check, "keys and types match %s%s" % (f["file"], " (%d lines no decoder reads)" % unknown if unknown else ""))
            if f["form"] == "chapters":
                ch = got.get("chapters") if isinstance(got, dict) else None
                first = ch[0] if isinstance(ch, list) and ch and isinstance(ch[0], dict) else {}
                found["ANCHOR"] = first.get("anchor") if isinstance(first.get("anchor"), str) else None
            if f["form"] == "questions":
                q = next((o["question"] for o in got if isinstance(o, dict) and isinstance(o.get("question"), dict)
                          and isinstance(o["question"].get("id"), str)), None)
                found["QID"] = q["id"] if q else None

    def cleanup(self):
        """Kills only the names this run created (create exit 0), never every listed row (#2497 r1 F1)."""
        for name in sorted(self.created):
            self.run(self.argv("kill", name))
        shutil.rmtree(self.root, ignore_errors=True)


def main(argv=None):
    ap = argparse.ArgumentParser(description="Check a dch shim against interface 1.0 (docs/session-backend.md).")
    ap.add_argument("shim", help="the shim's absolute path (the Settings \"dch shim\" value)")
    ap.add_argument("--verbose", action="store_true", help="print every call, its exit and its stdout")
    ap.add_argument("--only", nargs="+", metavar="VERB", choices=GROUPS, help="run these verbs' checks only")
    ap.add_argument("--timeout", type=float, default=10.0, help="seconds per call (default 10; say takes 75)")
    a = ap.parse_args(argv)
    if not (os.path.isabs(a.shim) and os.path.isfile(a.shim) and os.access(a.shim, os.X_OK)):
        print("check.py: %s is not an absolute path to an executable file" % a.shim, file=sys.stderr)
        return 2
    if not 0 < a.timeout <= 600:
        print("check.py: --timeout must be in (0, 600]", file=sys.stderr)
        return 2
    kit = Kit(a.shim, a.verbose, a.only, a.timeout)
    print("dch shim conformance, interface 1.0: %s" % a.shim)
    try:
        kit.check_info()
        try:
            listed = kit.check_list_create()
        except Abort as e:
            kit.fail("setup", "the shim does not isolate by DCH_SOCKET_DIR (%s); no other check ran, so no real session "
                     "was touched" % e)
            listed = None
        if listed:
            if kit.wants("read"):
                kit.check_read()
            kit.check_send_keys()
            if kit.wants("rename"):
                kit.check_rename()
            if kit.wants("attach"):
                kit.check_attach()
            if kit.wants("kill"):
                kit.check_kill()
            kit.check_optional()
        elif listed is not None:
            kit.fail("setup", "create %s never showed in list: the checks that need a session did not run" % MAIN)
    finally:
        kit.cleanup()
    count = {w: sum(1 for x, _ in kit.lines if x == w) for w in ("PASS", "FAIL", "SKIP")}
    print("%d passed, %d failed, %d skipped" % (count["PASS"], count["FAIL"], count["SKIP"]))
    return 1 if count["FAIL"] else 0


if __name__ == "__main__":
    sys.exit(main())
