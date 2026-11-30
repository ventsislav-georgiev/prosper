#!/usr/bin/env python3
"""Test shard planner for .github/workflows/test.yml (#2244). Stdlib only.

Every shard job runs the same deterministic plan over the same inputs, so all
shards agree on the partition without a plan job:

  timings <log> [--out FILE]
      Per-class seconds from a CI test log ("Test Suite 'X' passed|failed at"
      followed by "Executed N tests ... in T (" lines), as JSON rounded to 0.1.
      Regenerate scripts/ci/test-timings.json from a green run's job log:
        python3 -I -B scripts/ci/test_shards.py timings job.log --out scripts/ci/test-timings.json

  plan --list FILE --timings FILE --count N --index I [--summary FILE]
      Prints the --filter regex for shard I of N (1-based). FILE is the output
      of `swift test list` (lines "Module.Class/testMethod"). Greedy
      longest-first into the lightest shard; classes missing from the timings
      get the median weight; ties break by name, then by shard index.

  plan --list FILE --timings FILE --count N --check
      Computes all N partitions and fails (exit 1) unless every listed class is
      in exactly one shard and each shard's regex matches exactly its own
      classes' lines of FILE.
"""

import argparse
import json
import re
import sys

TEST_LINE = re.compile(r"^(\w+)\.(\w+)/\S")
NESTED_LINE = re.compile(r"^\w+(?:\.\w+)*/\S")  # any test id; one TEST_LINE cannot read (Module.Outer.Inner/t, Module/f()) is in no shard
SUITE_END = re.compile(r"Test Suite '([^']+)' (?:passed|failed) at ")
EXECUTED = re.compile(r"Executed \d+ tests?, .* in ([0-9.]+) \(")
AGGREGATES = {"All tests", "Selected tests", "debug.xctest"}


def parse_timings(lines):
    """Class -> seconds from xctest suite-end lines; aggregate suites skipped."""
    out = {}
    pending = None
    for line in lines:
        m = SUITE_END.search(line)
        if m:
            name = m.group(1)
            pending = None if name in AGGREGATES or name.endswith(".xctest") else name
            continue
        if pending is not None:
            m = EXECUTED.search(line)
            if m:
                out[pending] = round(out.get(pending, 0.0) + float(m.group(1)), 1)
                pending = None
    return dict(sorted(out.items()))


def parse_list(lines):
    """Sorted unique (module, class) pairs from `swift test list` output."""
    found = set()
    for line in lines:
        m = TEST_LINE.match(line.strip())
        if m:
            found.add((m.group(1), m.group(2)))
    return sorted(found)


def tenths(seconds):
    return int(round(float(seconds) * 10))


def median_tenths(timings):
    vals = sorted(tenths(v) for v in timings.values())
    if not vals:
        return 10  # shortcut: 1 s per class with an empty timings file; only on a fresh repo
    return vals[len(vals) // 2]


def partition(classes, timings, count):
    """Greedy LPT: list of `count` shards, each (load in tenths, [(module, class)])."""
    if count < 1:
        raise ValueError("count must be >= 1")
    default = median_tenths(timings)
    weighted = sorted(
        ((tenths(timings[c]) if c in timings else default, m, c) for m, c in set(classes)),
        key=lambda t: (-t[0], t[2], t[1]),
    )
    shards = [[0, []] for _ in range(count)]
    for w, m, c in weighted:
        lightest = min(range(count), key=lambda i: (shards[i][0], i))
        shards[lightest][0] += w
        shards[lightest][1].append((m, c))
    return [(load, sorted(members)) for load, members in shards]


def shard_regex(members):
    """Anchored regex matching "Module.Class/..." for exactly these classes."""
    by_module = {}
    for m, c in members:
        by_module.setdefault(m, []).append(c)
    if not by_module:
        return "^$"  # matches no test line
    parts = [rf"{m}\.(?:{'|'.join(sorted(cs))})" for m, cs in sorted(by_module.items())]
    body = parts[0] if len(parts) == 1 else "(?:" + "|".join(parts) + ")"
    return f"^{body}/"


def check(lines, classes, timings, count):
    """Problems (empty when sound) with the N-way partition of `classes`."""
    problems = []
    shards = partition(classes, timings, count)
    seen = {}
    for i, (_, members) in enumerate(shards, 1):
        for mc in members:
            seen.setdefault(mc, []).append(i)
    for mc in classes:
        where = seen.get(mc, [])
        if len(where) != 1:
            problems.append(f"{mc[0]}.{mc[1]} in shards {where}")
    # A listed test the parser cannot read (a nested class "M.Outer.Inner/t", a Swift Testing "M/f()") would be in no
    # shard and never run: fail on it instead.
    problems += [f"unparsed test line {s.strip()!r}" for s in lines if NESTED_LINE.match(s.strip()) and not TEST_LINE.match(s.strip())]
    tests = [s.strip() for s in lines if TEST_LINE.match(s.strip())]
    for i, (_, members) in enumerate(shards, 1):
        rx = re.compile(shard_regex(members))
        own = set(members)
        for t in tests:
            m = TEST_LINE.match(t)
            if bool(rx.search(t)) != ((m.group(1), m.group(2)) in own):
                problems.append(f"shard {i} regex wrong for {t}")
    return problems


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    t = sub.add_parser("timings")
    t.add_argument("log")
    t.add_argument("--out")
    p = sub.add_parser("plan")
    p.add_argument("--list", required=True)
    p.add_argument("--timings", required=True)
    p.add_argument("--count", type=int, required=True)
    p.add_argument("--index", type=int)
    p.add_argument("--summary")
    p.add_argument("--check", action="store_true")
    a = ap.parse_args(argv)

    if a.cmd == "timings":
        with open(a.log, encoding="utf-8", errors="replace") as f:
            data = parse_timings(f)
        text = json.dumps(data, indent=1, sort_keys=True) + "\n"
        if a.out:
            with open(a.out, "w", encoding="utf-8") as f:
                f.write(text)
        else:
            sys.stdout.write(text)
        print(f"{len(data)} classes, {sum(data.values()):.1f} s", file=sys.stderr)
        return 0

    with open(a.list, encoding="utf-8", errors="replace") as f:
        lines = f.read().splitlines()
    with open(a.timings, encoding="utf-8") as f:
        timings = json.load(f)
    classes = parse_list(lines)
    if not classes:
        print(f"::error::no Module.Class/test lines in {a.list}", file=sys.stderr)
        return 1
    if a.count < 1:
        print("::error::--count must be >= 1", file=sys.stderr)
        return 2
    if a.check:
        problems = check(lines, classes, timings, a.count)
        for msg in problems[:50]:
            print(f"::error::shard plan: {msg}", file=sys.stderr)
        if problems:
            return 1
        print(f"shard plan ok: {len(classes)} classes in exactly one of {a.count} shards")
        return 0
    if a.index is None or not 1 <= a.index <= a.count:
        print("::error::--index must be in 1..--count", file=sys.stderr)
        return 2
    load, members = partition(classes, timings, a.count)[a.index - 1]
    regex = shard_regex(members)
    if a.summary:
        unknown = sum(1 for _, c in members if c not in timings)
        with open(a.summary, "w", encoding="utf-8") as f:
            f.write(
                f"Shard {a.index}/{a.count}: {len(members)} of {len(classes)} classes, "
                f"estimated {load / 10:.1f} s ({unknown} without a timing, median weight)\n"
            )
    print(regex)
    return 0


if __name__ == "__main__":
    sys.exit(main())
