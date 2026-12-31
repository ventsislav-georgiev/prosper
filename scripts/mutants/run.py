#!/usr/bin/env python3
"""Mutation-check runner (#1578). Stdlib only; run with python3 -I.

  run.py [--dry-run] [--root DIR] [--logs DIR] [--timeout S] LIST.json...
  run.py --anchors [--root DIR] LIST.json...   (no swift: every row's old occurs exactly once in its file)
  run.py --plan --shards N [--budget S] [--lists GLOB] [--since REV [--day D]] [--root DIR]   (prints a GitHub matrix)

--since REV keeps only the lists touched in REV..HEAD (see changed_lists; an unknown REV keeps all) plus the
day's rotation slice (entry % ROTATION == D % ROTATION, default today's UTC day number) as far as --shards x --budget allows.

Each list is {"entry", "filter", "mutants": [{"name", "file", "old", "new", "expect"}]}
(see README.md). Per list the filter runs once unmutated (it must pass and run tests,
or every mutant would read as killed); then per mutant: apply, build, test
(its own `filter` first where that is green alone, the whole one unless that is red), restore.
Results: KILLED (tests red), SURVIVED (tests green), BROKEN (apply failed, build error
or red baseline), HANG (timeout). Exit 1 if a "killed" mutant SURVIVED or any is
BROKEN, HANG or NOT RUN (--budget spent). --dry-run applies and restores the text only and runs no swift.
"""
import argparse
import datetime
import glob
import json
import os
import re
import signal
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
LISTS = os.path.join(HERE, "lists")
# Never mutate a clipboard, event, defaults, delete or sandbox guard (the operator's rule).
GUARD = re.compile(r"pasteboard|cgevent|userdefaults|\bdefaults\b|remove(item|file)|trashitem|unlink|rmdir|delet|sandbox", re.I)
SWIFT = ["swift"]
FLAGS = ["--disable-keychain", "--build-system", "native"]


def problems(lst):
    """Schema and safety errors of one parsed list; [] when it is fine."""
    errs = []
    if not isinstance(lst, dict) or not isinstance(lst.get("filter"), str) or not lst["filter"].strip():
        return ["needs a non-empty string 'filter'"]
    if "entry" not in lst:
        errs.append("needs 'entry'")
    ms = lst.get("mutants")
    if not isinstance(ms, list) or not ms:
        return errs + ["needs a non-empty 'mutants' array"]
    seen = set()
    for i, m in enumerate(ms):
        if not isinstance(m, dict):
            errs.append(f"mutant {i}: not an object")
            continue
        n = m.get("name")
        if not isinstance(n, str) or not n or n in seen:
            errs.append(f"mutant {i}: missing or duplicate name")
        seen.add(n)
        f = m.get("file")
        if not isinstance(f, str) or not f or os.path.isabs(f) or ".." in f.split("/"):
            errs.append(f"{n}: 'file' must be repo-relative")
        if not isinstance(m.get("old"), str) or not m["old"] or not isinstance(m.get("new"), str) or m["old"] == m["new"]:
            errs.append(f"{n}: 'old' (non-empty) and 'new' must be strings that differ")
        elif GUARD.search(m["old"] + "\n" + m["new"] + "\n" + f):
            errs.append(f"{n}: touches a clipboard, event, defaults, delete or sandbox guard")
        if m.get("expect") not in ("killed", "survives"):
            errs.append(f"{n}: 'expect' must be killed or survives")
    return errs


class Mutant:
    """Applies one mutant; restores the file byte for byte on exit, also on an exception."""

    def __init__(self, root, m):
        self.path = os.path.join(root, m["file"])
        self.m = m
        self.orig = None

    def __enter__(self):
        with open(self.path, "rb") as fh:
            self.orig = fh.read()
        text = self.orig.decode("utf-8")
        n = text.count(self.m["old"])
        if n != 1:
            raise ValueError(f"'old' occurs {n} times in {self.m['file']}")
        want = text.replace(self.m["old"], self.m["new"]).encode("utf-8")
        try:
            with open(self.path, "wb") as fh:
                fh.write(want)
            with open(self.path, "rb") as fh:
                if fh.read() != want or want == self.orig:
                    raise ValueError("the change did not land")
        except BaseException:  # __exit__ does not run when __enter__ raises
            self.__exit__()
            raise
        return self

    def __exit__(self, *exc):
        if self.orig is not None:
            with open(self.path, "wb") as fh:
                fh.write(self.orig)
            with open(self.path, "rb") as fh:
                assert fh.read() == self.orig, f"restore of {self.path} failed"
        return False


def swift(args, app, log, timeout):
    """Runs swift in its own process group; returns (exit code or None on timeout, output)."""
    env = dict(os.environ, PROSPER_HEAVY_TESTS="1", NSUnbufferedIO="YES")
    # Same SDK as test.yml; the python3 shim would otherwise hand down the CLT SDK.
    env["SDKROOT"] = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"],
                                    capture_output=True, text=True, check=True).stdout.strip()
    with open(log, "ab") as out:
        out.write(("$ swift " + " ".join(args) + "\n").encode())
        out.flush()
        p = subprocess.Popen(SWIFT + args, cwd=app, env=env, stdout=out, stderr=subprocess.STDOUT,
                             start_new_session=True)
        try:
            rc = p.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            rc = None
        finally:
            if p.poll() is None:  # timeout or interrupt: end the run and its xctest child
                os.killpg(p.pid, signal.SIGKILL)
                p.wait()
    with open(log, "rb") as fh:
        return rc, fh.read().decode("utf-8", "replace")


_TEST_FILES = {}


# #2436 QA r1308: a raw string closes only on its own hash count, and a """ opener needs a newline after it
# (`#""""#` is a one-line raw string holding "").
_SKIP = re.compile(r'(#*)"""[ \t]*\n.*?"""\1(?!#)|(#+)"[^\n]*?"\2(?!#)|"(?:\\.|[^"\\\n])*"|//[^\n]*|/\*.*?\*/', re.S)
_TOK = re.compile(r"\b(class|extension|struct|enum|actor|protocol)\s+(\w+)|\bfunc\s+(\w+)|([{}])")
_NOT_TYPE = {"func", "var", "let", "init", "subscript", "override", "final", "static", "private", "public", "internal", "open"}


def scan_swift(t):
    """Per-class view of one Swift source: ({class declared}, {class: {funcs that are direct members of
    its class or extension bodies}}). A func inside a func body or inside a nested struct/enum is not a member.
    shortcut: strings and comments are blanked by regex (nested block comments and a quote inside a string
    interpolation are not handled), good enough for app/Tests; upgrade if a test file trips it."""
    t = _SKIP.sub(" ", t)
    own, members, stack, pending = set(), {}, [], None
    for m in _TOK.finditer(t):
        kind, name, fn, br = m.groups()
        if kind:
            if name in _NOT_TYPE:  # `class func`, `static class var`
                continue
            pending = (kind, name)
            if kind == "class":
                own.add(name)
        elif fn:
            top = stack[-1] if stack else None
            if top and top[0] in ("class", "extension"):
                members.setdefault(top[1], set()).add(fn)
        elif br == "{":
            stack.append(pending or (None, None))
            pending = None
        elif stack:
            stack.pop()
    return own, members


def test_files(root):
    """Per app/Tests file: (classes declared, {class or extended class: direct member funcs}); read once per root."""
    if root not in _TEST_FILES:
        out = []
        for d, _, fs in os.walk(os.path.join(root, "app", "Tests")):
            for f in fs:
                if f.endswith(".swift"):
                    with open(os.path.join(d, f), encoding="utf-8", errors="replace") as fh:
                        out.append(scan_swift(fh.read()))
        _TEST_FILES[root] = out
    return _TEST_FILES[root]


def whole_filter(lst):
    """The list's filter plus every row's own `filter` it does not select, so that each row's test runs. 2026-12-25: 32 rows of
    16 lists named a test outside their list's filter and could only read as survived."""
    out = [str(lst.get("filter", ""))]
    for m in lst.get("mutants", []):
        for alt in re.split(r"\|(?![^()]*\))", str(m.get("filter") or "") if isinstance(m, dict) else ""):
            if alt and not any(re.search(f, alt if "/" in alt else alt + "/test") for f in out):
                out.append(alt)
    return "|".join(out)


def filter_problems(flt, root):
    """--dry-run: every plain Class or Class/test in the filter must select a test in app/Tests.
    A Class must be declared as a class (an extension adds rows, its file name is not a class);
    a Class/test needs a func that is a direct member of that class or of an extension of it
    (#2436: another class in the same file declaring that func does not count)."""
    files = test_files(root)
    errs = []
    try:
        re.compile(flt)
    except re.error as e:
        errs.append(f"filter is not a valid regex: {e}")
    alts = []
    for alt in re.split(r"\|(?![^()]*\))", flt):  # split on | outside parentheses
        g = re.fullmatch(r"(\w+)/\((.*)\)", alt)
        alts += [g.group(1) + "/" + t for t in g.group(2).split("|")] if g else [alt]
    for alt in alts:
        cls, _, fn = alt.partition("/")
        if not re.fullmatch(r"\w+", cls) or (fn and not re.fullmatch(r"\w+", fn)):
            continue  # a regex: shortcut, not checked
        # shortcut: names match as prefixes (the filter is a regex over Class/test), like the xctest filter.
        if not any(n.startswith(cls) for own, _ in files for n in own):
            errs.append(f"filter class {cls} not found")
        elif fn and not any(f.startswith(fn) for _, mem in files for n, fs in mem.items() if n.startswith(cls) for f in fs):
            errs.append(f"filter test {alt} not found")
    return errs


def tail(text, n=40):
    """The last n lines, led by the compile errors and failed test cases above them (#1884: a 40-line
    tail showed only warnings for a build error and only passing rows for a red baseline)."""
    lines = text.splitlines()
    hits = [l for l in lines[:-n] if ": error:" in l or "' failed (" in l][:20]
    return "\n".join(hits + (["..."] if hits else []) + lines[-n:])


def run_list(path, root, logs, timeout, dry, stop_at):
    with open(path, encoding="utf-8") as fh:
        lst = json.load(fh)
    rows = []
    errs = problems(lst)
    name = os.path.basename(path)
    if errs:
        return [(name, "-", "-", "BROKEN", "; ".join(errs))]
    app = os.path.join(root, "app")
    stem = os.path.join(logs, os.path.splitext(name)[0])
    test = ["test", "--skip-build"] + FLAGS + ["--filter", whole_filter(lst)]
    if time.time() > stop_at:
        # #1884: no baseline either once the budget is spent; 35+ late baselines (~65 s each) ran shards into the step limit.
        return [(name, m["name"], m["expect"], "NOT RUN", "--budget spent; move lists to another shard") for m in lst["mutants"]]
    base = None
    if dry:
        base = "; ".join(filter_problems(whole_filter(lst), root)) or None
    else:
        log = stem + ".baseline.log"
        rc, out = swift(["build", "--build-tests"] + FLAGS, app, log, timeout)
        if rc == 0:
            rc, out = swift(test, app, log, timeout)
        if rc != 0 or not re.search(r"Executed [1-9][0-9]* tests?", out):
            base = "baseline red or ran no test, see " + os.path.basename(log)
            print("::group::" + name + " baseline log tail\n" + tail(out) + "\n::endgroup::")
    # A row's own filter may end it only when it is green alone on the unmutated tree: a test can need another one before it.
    alone = set()
    for i, own in enumerate(dict.fromkeys(str(m.get("filter") or "") for m in lst["mutants"]) if not (dry or base) else []):
        if own and time.time() <= stop_at:
            rc, out = swift(test[:-1] + [own], app, f"{stem}.alone{i}.log", timeout)
            if rc == 0 and re.search(r"Executed [1-9][0-9]* tests?", out):
                alone.add(own)
            else:
                print(f"{name}: {own} is red or empty when run alone, its rows take the whole filter", flush=True)
    for m in lst["mutants"]:
        row = [name, m["name"], m["expect"]]
        if base:
            rows.append(tuple(row + ["BROKEN", base]))
            continue
        if time.time() > stop_at:
            rows.append(tuple(row + ["NOT RUN", "--budget spent; move lists to another shard"]))
            continue
        log = f"{stem}.{re.sub(r'[^A-Za-z0-9_.-]', '_', m['name'])}.log"
        try:
            with Mutant(root, m):
                if dry:
                    res, note = "APPLIED", "applied and restored, no swift run"
                else:
                    rc, _ = swift(["build", "--build-tests"] + FLAGS, app, log, timeout)
                    if rc != 0:
                        res, note = ("HANG", "build timed out") if rc is None else ("BROKEN", "build error")
                    else:
                        # The row's own test first: red ends it. The whole filter only where that is green or ran nothing
                        # (2026-12-29: 3068 m4 let every start of three classes wait for its limit and hit --timeout).
                        rc, own = 0, str(m.get("filter") or "")
                        if own in alone:
                            rc, out = swift(test[:-1] + [own], app, log, timeout)
                            if rc and not re.search(r"Executed [1-9][0-9]* tests?", out):
                                rc = 0
                        if rc == 0:
                            rc, _ = swift(test, app, log, timeout)
                        res = "HANG" if rc is None else "SURVIVED" if rc == 0 else "KILLED"
                        note = os.path.basename(log)
        except (OSError, ValueError, UnicodeDecodeError) as e:
            res, note = "BROKEN", str(e)
        rows.append(tuple(row + [res, note]))
        print(" | ".join(rows[-1]), flush=True)
        if failed(rows[-1]) and not dry and os.path.exists(log):
            with open(log, "rb") as fh:
                text = fh.read().decode("utf-8", "replace")
            print("::group::" + m["name"] + " log tail\n" + tail(text) + "\n::endgroup::", flush=True)
    return rows


def failed(row):
    res, expect = row[3], row[2]
    return res in ("BROKEN", "HANG", "NOT RUN") or (res == "SURVIVED" and expect == "killed")


def filter_classes(flt):
    """Plain class names of a --filter regex (same split as filter_problems; regex alternatives are skipped)."""
    out = set()
    for alt in re.split(r"\|(?![^()]*\))", flt):
        g = re.fullmatch(r"(\w+)/\(.*\)", alt)
        cls = g.group(1) if g else alt.partition("/")[0]
        if re.fullmatch(r"\w+", cls):
            out.add(cls)
    return out


# A filter class named by more than this many lists is a common row (the whole-tree guard rows most filters
# carry); a change to its test file keeps no list (#1884: on 2026-11-21 they kept 205 of 218 lists).
COMMON = 10


def anchor_near(path, olds, hunks, slack=3):
    """True when an `old` no longer occurs exactly once in `path` (a broken anchor, returned as None) or a hunk
    (new-side line range) lies within `slack` lines of one; else False. #1884: a far hunk keeps nothing."""
    try:
        with open(path, encoding="utf-8") as fh:
            text = fh.read()
    except OSError:
        return None
    near = False
    for old in olds:
        if text.count(old) != 1:
            return None
        first = text[:text.index(old)].count("\n") + 1
        last = first + old.rstrip("\n").count("\n")
        near = near or any(lo <= last + slack and hi >= first - slack for lo, hi in hunks)
    return near


def hunks_of(diff):
    """New-side (first, last) line ranges of `git diff -U0` output; a pure deletion is the line it follows."""
    out = []
    for m in re.finditer(r"^@@ -\S+ \+(\d+)(?:,(\d+))? @@", diff, re.M):
        start, n = int(m.group(1)), int(m.group(2) or 1)
        out.append((start, start + max(n, 1) - 1))
    return out


def changed_lists(files, root, since):
    """Lists to run with their priority (lower first): {file: rank}. All (rank 3) when `since` is unknown to
    git. Else: 0 a broken anchor in a changed mutated file; 2 the list JSON changed (1 is the day's slice, see plan); (3, -newest commit time)
    a diff hunk within 3 lines of a mutant's `old`, or a changed test file of a list-specific (not COMMON)
    filter class."""
    def git(*a):
        return subprocess.run(["git", "-C", root] + list(a), capture_output=True, text=True)
    if git("rev-parse", "--verify", "-q", since + "^{commit}").returncode != 0:
        return {f: (3, 0) for f in files}
    d = git("diff", "--name-only", since + "..HEAD")
    if d.returncode != 0:
        return {f: (3, 0) for f in files}
    changed = set(d.stdout.split())
    tests = {}  # test file -> source text, only those under app/Tests
    for dp, _, fs in os.walk(os.path.join(root, "app", "Tests")):
        for f in fs:
            if f.endswith(".swift"):
                with open(os.path.join(dp, f), encoding="utf-8", errors="replace") as fh:
                    tests[os.path.relpath(os.path.join(dp, f), root)] = fh.read()
    lists = {}
    for f in files:
        with open(f, encoding="utf-8") as fh:
            lists[f] = json.load(fh)
    named = {}
    for lst in lists.values():
        for c in filter_classes(whole_filter(lst)):
            named[c] = named.get(c, 0) + 1
    hunks, newest = {}, {}

    def when(paths):
        key = tuple(sorted(paths))
        if key not in newest:
            out = git("log", "-1", "--format=%ct", since + "..HEAD", "--", *key).stdout.strip()
            newest[key] = int(out) if out.isdigit() else 0
        return newest[key]
    keep = {}
    for f, lst in lists.items():
        if os.path.relpath(f, root) in changed:
            keep[f] = (2, 0)
            continue
        ms = [m for m in lst.get("mutants", []) if isinstance(m, dict) and m.get("file") in changed]
        why = set()
        for src in {m["file"] for m in ms}:
            if src not in hunks:
                hunks[src] = hunks_of(git("diff", "-U0", since + "..HEAD", "--", src).stdout)
            near = anchor_near(os.path.join(root, src), [m["old"] for m in ms if m["file"] == src and isinstance(m.get("old"), str)], hunks[src])
            if near is None:
                keep[f] = (0, 0)
                break
            if near:
                why.add(src)
        if f in keep:
            continue
        own = [c for c in filter_classes(whole_filter(lst)) if named[c] <= COMMON]
        # shortcut: a class is matched by `class|extension|struct Name` prefix anywhere in a test file, like the filter.
        for c in own:
            rx = re.compile(r"\b(class|extension|struct)\s+" + c)
            why |= {t for t, src in tests.items() if t in changed and rx.search(src)}
        if why:
            keep[f] = (3, -when(why))
    return keep


# Seconds per list (build + unmutated run: the first row of a list ran 109 s above that list's median row, mean 120) and
# per mutant (median 117, mean 122, p90 180 over 397 non-first rows), measured on the 2026-12-20 nightly (run 50608756823:
# all three shards overran 15000 s by 42-85 s and left 48 rows NOT RUN, the old 60 + 110 estimate was ~14% low) and on the
# 2026-12-20 waves (runs 50641445037, 50648837799, 50657725647, 50661270023, 50663284390, 50680729443; 445 rows in all).
# EST_MUTANT_OF: lists (by number) whose mean non-first row is over 10% above the default (>132 s, at least 2 such rows),
# rounded up to 5 s; 1638, 1645, 1785, 1544, 896, 1570, 1997 and 1959 are from #1909 (2026-11-23), no new data. 2793 and 2795
# are from the nightly of 2026-12-25 (run 51774057624, 47 rows NOT RUN); 2820 is a guess after them.
# 2823, 2826, 2835 and 2839 are from its last shard, a bit above their mean row so that the whole list fits (their first
# rows took 376 to 608 s); 2849, 2850, 2853, 2854 and 2856 are guesses after them.
# 1720, 2796, 2825, 2909 and 2961 are from the nightly of 2026-12-26 (run 51934820154, shard 0), 2968 to
# 2978 from its shard 1 (a bit above the mean row where the slow first one counts); 2982 and 2985 are guesses after 2972.
# The last lines (1419 to 2966) and 1071, 1566, 1785 and 2793 are from the nightly of 2026-12-27 (run 52096073127: all three
# shards spent their 15000 s and left 22 rows NOT RUN) and the wave before it; 2910 and 2965 are guesses after their neighbours.
# EST_LIST: the first rows of its 21 lists that did not open a job ran about 160 s above their list's other rows, of the
# wave before 164 (96 to 228). A job's own first build is a step of its own, outside of the budget.
EST_LIST, EST_MUTANT = 160, 120
EST_MUTANT_OF = {1638: 125, 1645: 145, 1785: 190, 1544: 140, 896: 125, 1570: 140, 1247: 210, 1997: 860, 1959: 750,
                 1026: 140, 1071: 170, 1242: 140, 1550: 140, 1563: 140, 1564: 145, 1566: 175, 1568: 150, 1623: 170,
                 1625: 145, 1630: 140, 1860: 200, 2755: 200, 2756: 180, 2759: 190, 2760: 190, 2761: 145, 2762: 200,
                 2764: 200, 2793: 320, 2795: 230, 2796: 240, 2820: 230, 2823: 170, 2825: 200, 2826: 215, 2835: 320,
                 2839: 300, 2849: 230, 2850: 230, 2853: 230, 2854: 230, 2856: 230,
                 1720: 185, 2909: 180, 2961: 260, 2968: 170, 2971: 335, 2972: 240, 2973: 150, 2975: 275, 2976: 270,
                 2978: 245, 2982: 240, 2985: 240,
                 1419: 150, 1538: 175, 1601: 185, 1615: 195, 1622: 200, 1629: 175, 1636: 185, 2857: 395, 2858: 415,
                 2859: 395, 2863: 135, 2869: 160, 2205: 140, 2457: 155, 2709: 140, 2751: 190, 2966: 265,
                 2910: 180, 2965: 200}


# Days in which the nightly's rotation passes every list once (#2987). At 7 a day's slice had grown to over three times what
# the night holds, and 506 of 842 lists never got a turn. By estimate 42 gives a mean of about 26000 s a day and leaves the
# rest of 3 x 15000 s to changed lists. test_plan.py goes red when a day's slice no longer fits: then add 7 (49 since #3171, 56 now).
ROTATION = 56


def plan(pattern, shards, root=REPO, since=None, budget=0, day=None):
    """Matrix of at most `shards` jobs. Without a `budget`: every list, greedy by estimated time. With one:
    lists in priority order (with `since`: broken anchors, then the rotation slice of day number `day` (rank 1: entry number
    % ROTATION == day % ROTATION, changed or not), then changed_lists' others) each go to the least loaded job that stays within `budget`, else
    to a new job, else they are deferred: never planned, printed to stderr and $GITHUB_STEP_SUMMARY."""
    files = sorted(glob.glob(os.path.join(root, "scripts", "mutants", "lists", pattern)))
    files = [f for f in files if f.endswith(".json")]

    def cost(f):
        with open(f, encoding="utf-8") as fh:
            n = os.path.basename(f)[:-5]
            return EST_LIST + EST_MUTANT_OF.get(int(n) if n.isdigit() else 0, EST_MUTANT) * len(json.load(fh).get("mutants", []))
    if since:
        rank = changed_lists(files, root, since)
        if day is not None:
            for f in files:
                if rank.get(f, (3, 0))[0] > 1 and int(re.match(r"\d*", os.path.basename(f)).group() or 0) % ROTATION == day % ROTATION:  # 2223-seam.json: leading digits
                    rank[f] = (1, 0)  # ahead of changed lists: a slice that is pushed out waits ROTATION days for its next turn
        files = sorted(rank, key=lambda f: (rank[f], f))
    sizes = {f: cost(f) for f in files}
    jobs, deferred = [], []
    if budget > 0:
        for f in files:
            j = min(jobs, key=lambda j: j[0], default=None)
            if j is None or j[0] + sizes[f] > budget:
                if len(jobs) >= shards or sizes[f] > budget:
                    deferred.append(f)
                    continue
                j = [0, []]
                jobs.append(j)
            j[0] += sizes[f]
            j[1].append(os.path.relpath(f, root))
    else:
        jobs = [[0, []] for _ in range(min(shards, len(sizes)))]
        for f in sorted(sizes, key=lambda f: (-sizes[f], f)):
            j = min(jobs, key=lambda j: j[0])
            j[0] += sizes[f]
            j[1].append(os.path.relpath(f, root))
    if deferred:
        text = (f"Deferred {len(deferred)} lists (~{sum(sizes[f] for f in deferred)} s est, over {shards} x {budget} s); "
                f"each runs again on its rotation day within {ROTATION} days:\n"
                + "\n".join(f"- {os.path.basename(f)} ~{sizes[f]} s" for f in deferred) + "\n")
        print(text, file=sys.stderr)
        if os.environ.get("GITHUB_STEP_SUMMARY"):
            with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as fh:
                fh.write(text)
    return {"include": [{"shard": i, "lists": " ".join(j[1])} for i, j in enumerate(jobs)]}


def interrupted(*_):
    raise KeyboardInterrupt


def check_anchors(paths, root):
    """--anchors: print each row whose `old` is not exactly once in its file; 1 if any (a CI step, seconds)."""
    bad, n, cache = 0, 0, {}
    for p in paths:
        with open(p, encoding="utf-8") as fh:
            ms = json.load(fh).get("mutants") or []
        for m in ms:
            n += 1
            f = m.get("file", "")
            if f not in cache:
                try:
                    with open(os.path.join(root, f), encoding="utf-8") as fh:
                        cache[f] = fh.read()
                except OSError:
                    cache[f] = None
            c = -1 if cache[f] is None else cache[f].count(m.get("old", ""))
            if c != 1:
                bad += 1
                print(f"{os.path.basename(p)}: {m.get('name')}: 'old' occurs {c if c >= 0 else 'n/a (no such file)'} times in {f}")
    print(f"{n} rows, {bad} not anchored exactly once")
    return 1 if bad else 0


def main(argv):
    ap = argparse.ArgumentParser()
    ap.add_argument("lists", nargs="*")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--root", default=REPO, help="repo root to mutate (default: this checkout)")
    ap.add_argument("--logs", default=os.path.join(REPO, "app", "mutants-logs"))
    ap.add_argument("--timeout", type=int, default=1800, help="seconds per swift build or test run")
    ap.add_argument("--budget", type=int, default=0,
                    help="seconds after which no new list or mutant starts (0: none); --plan: seconds per job")
    ap.add_argument("--plan", action="store_true")
    ap.add_argument("--anchors", action="store_true", help="fail unless every row's old occurs exactly once in its file (no swift, no logs)")
    ap.add_argument("--shards", type=int, default=5)
    ap.add_argument("--lists", dest="pattern", default="*.json")
    ap.add_argument("--since", help="--plan: keep only lists whose files changed in REV..HEAD (unknown REV: all)"
                                     " plus today's rotation slice")
    ap.add_argument("--day", type=int, help="--plan --since: day number of the rotation slice (default: today, UTC)")
    a = ap.parse_args(argv)
    if a.plan:
        day = a.day if a.day is not None else datetime.datetime.now(datetime.timezone.utc).toordinal()
        print(json.dumps(plan(a.pattern, max(1, a.shards), os.path.abspath(a.root), a.since or None, a.budget, day)))
        return 0
    if not a.lists:
        ap.error("no list given")
    if a.anchors:
        return check_anchors(a.lists, os.path.abspath(a.root))
    os.makedirs(a.logs, exist_ok=True)
    # GitHub cancels with SIGINT then SIGTERM: both unwind through Mutant.__exit__.
    signal.signal(signal.SIGTERM, interrupted)
    t0, rows = time.time(), []
    for p in a.lists:
        rows += run_list(p, os.path.abspath(a.root), a.logs, a.timeout, a.dry_run,
                         t0 + a.budget if a.budget > 0 else float("inf"))
    bad = [r for r in rows if failed(r)]
    md = ["| list | mutant | expect | result | note |", "|---|---|---|---|---|"]
    md += ["| " + " | ".join(c.replace("|", "\\|") for c in r) + " |" for r in rows]
    md.append(f"\n{len(rows)} rows, {len(bad)} failing, {int(time.time() - t0)} s")
    text = "\n".join(md) + "\n"
    print(text)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as fh:
            fh.write(text)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
