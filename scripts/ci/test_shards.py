#!/usr/bin/env python3
r"""Test shard planner for .github/workflows/test.yml (#2244, #2247) and heavy.yml (#2283). Stdlib only.

Every shard job runs the same deterministic plan over the same inputs, so all
shards agree on the partition without a plan job:

  timings <log> [--out FILE] [--tests-out FILE]
      From a CI test log: per-class seconds ("Test Suite 'X' passed|failed at"
      followed by "Executed N tests ... in T (" lines) to --out (or stdout), and
      per-test seconds ("Test Case '-[Module.Class method]' passed|failed|skipped
      (T seconds)") as "Class/method" to --tests-out. Both JSON, rounded to 0.1;
      the per-test file keeps only classes over TESTS_MIN_SHARE of the suite
      (the only ones a plan can split) and leaves out tests under 0.05 s
      (they weigh the per-test default, see plan). Regenerate both from a green run's job log
      (timestamped lines are fine):
        python3 -I -B scripts/ci/test_shards.py timings job.log \
          --out scripts/ci/test-timings.json --tests-out scripts/ci/test-method-timings.json

  list JSON [--out FILE]
      The test list `swift test list` prints (lines "Module.Class/testMethod", the
      same lines in the same order), from the JSON of the toolchain's
      swiftpm-xctest-helper, the program `swift test list` runs on macOS (#2256: no
      SwiftPM package load, and no `swift test` re-planning that left the cached
      tree relinking on the next build).

  plan --list FILE --timings FILE --test-timings FILE --count N --index I [--summary FILE]
       [--skip REGEX --selectors FILE]
      Prints the --filter regex for shard I of N (1-based). FILE is the output
      of `swift test list` or `list` (lines "Module.Class/testMethod").
      --selectors writes the shard's tests that the regex matches and --skip does
      not, comma-joined in list order: the -XCTest argument `swift test --filter
      REGEX --skip SKIP` hands xctest (both match by regex search on the line). The units are whole
      classes, except that a class whose seconds exceed half the per-shard mean
      (total / N * 0.5) is split into one unit per listed method, weighed by the
      per-test timings, so one heavy class cannot set the floor. Greedy
      longest-first into the lightest shard; a class missing from the class
      timings gets the class median; a method missing from the per-test timings
      gets the per-test median over the listed tests (a test left out of the file
      counts at OMITTED_MS there); ties break by name, then by shard index.

  plan ... --count N --check
      Computes all N partitions and fails (exit 1) unless every listed test is in
      exactly one shard and each shard's regex matches exactly its own tests'
      lines of FILE, or when a test line cannot be parsed. With --skip, also
      unless every listed test the skip regex leaves is in exactly one shard's
      selectors and every skipped one in none.
"""

import argparse
import json
import re
import sys

# A test id SwiftPM's --filter sees: "Module.Class/method", the XCTest selector name with no "()" (the log's
# "Test Case '-[Module.Class method]'" lines). Anything else listed (a Swift Testing "Module/f()", a nested
# "Module.Outer.Inner/t") is in no shard and fails --check.
TEST_LINE = re.compile(r"^(\w+)\.(\w+)/(\w+)$")
NESTED_LINE = re.compile(r"^\w+(?:\.\w+)*/\S")  # any test id; one TEST_LINE cannot read is in no shard
SUITE_END = re.compile(r"Test Suite '([^']+)' (?:passed|failed) at ")
EXECUTED = re.compile(r"Executed \d+ tests?, .* in ([0-9.]+) \(")
TEST_CASE = re.compile(r"Test Case '-\[\w+\.(\w+) (\w+)\]' (?:passed|failed|skipped) \(([0-9.]+) seconds\)")
AGGREGATES = {"All tests", "Selected tests", "debug.xctest"}
SPLIT_FRACTION = 0.5  # split a class above this share of the per-shard mean
# Per-test rows only for classes over 2% of the suite: a class splits above total / N * 0.5, i.e. 10% of the
# suite at 5 shards, so this keeps the file small (572 rows, not 2703) with room for any N up to 25 and for drift
# between regenerations.
TESTS_MIN_SHARE = 0.02
OMITTED_MS = 5  # a test under 0.05 s, left out of the per-test file (run 46456458470: 7318 such, mean 5 ms)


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


def parse_test_timings(lines, class_timings):
    """"Class/method" -> seconds (0.1) from xctest test-case end lines, for the classes over TESTS_MIN_SHARE of
    the suite in `class_timings`; tests under 0.05 s left out.

    A test reported twice (xctest repeats failures in its closing summary) counts once, at its longest.
    """
    floor = sum(class_timings.values()) * TESTS_MIN_SHARE
    out = {}
    for line in lines:
        m = TEST_CASE.search(line)
        if m:
            if class_timings.get(m.group(1), 0.0) <= floor:
                continue
            key = f"{m.group(1)}/{m.group(2)}"
            out[key] = max(out.get(key, 0.0), float(m.group(3)))
    return {k: round(v, 1) for k, v in sorted(out.items()) if round(v, 1) >= 0.1}


def parse_list(lines):
    """Sorted unique (module, class, method) triples from `swift test list` output."""
    found = set()
    for line in lines:
        m = TEST_LINE.match(line.strip())
        if m:
            found.add(m.groups())
    return sorted(found)


def ms(seconds):
    return int(round(float(seconds) * 1000))


def median(vals, empty):
    vals = sorted(vals)
    return vals[len(vals) // 2] if vals else empty


def units(tests, timings, test_timings, count):
    """[(weight ms, (module, class, method or None))]: whole classes, and the methods of each split class."""
    if count < 1:
        raise ValueError("count must be >= 1")
    tests = sorted(set(tests))
    # shortcut: 1 s per class with an empty timings file; only on a fresh repo
    class_default = median((ms(v) for v in timings.values()), 1000)
    test_default = median((ms(test_timings[f"{c}/{t}"]) if f"{c}/{t}" in test_timings else OMITTED_MS for _, c, t in tests), OMITTED_MS)
    classes = sorted({(m, c) for m, c, _ in tests})
    weight = {mc: ms(timings[mc[1]]) if mc[1] in timings else class_default for mc in classes}
    threshold = sum(weight.values()) / count * SPLIT_FRACTION
    out = [(w, (m, c, None)) for (m, c), w in weight.items() if w <= threshold]
    out += [
        (ms(test_timings[f"{c}/{t}"]) if f"{c}/{t}" in test_timings else test_default, (m, c, t))
        for m, c, t in tests
        if weight[(m, c)] > threshold
    ]
    return out


def partition(tests, timings, test_timings, count):
    """Greedy LPT: list of `count` shards, each (load in ms, sorted [(module, class, method or None)])."""
    weighted = sorted(units(tests, timings, test_timings, count), key=lambda u: (-u[0], u[1][1], u[1][2] or "", u[1][0]))
    shards = [[0, []] for _ in range(count)]
    for w, u in weighted:
        lightest = min(range(count), key=lambda i: (shards[i][0], i))
        shards[lightest][0] += w
        shards[lightest][1].append(u)
    return [(load, sorted(members, key=lambda u: (u[0], u[1], u[2] or ""))) for load, members in shards]


def shard_regex(members):
    r"""Anchored regex matching "Module.Class/method" for exactly these units.

    Whole classes: ^Module\.(?:A|B)/ (any method). A split class lists its methods, end-anchored so
    testFoo does not take testFooBar: Module\.Class/(?:testA|testB)$.
    """
    by_module, split = {}, {}
    for m, c, t in members:
        if t is None:
            by_module.setdefault(m, []).append(c)
        else:
            split.setdefault((m, c), []).append(t)
    parts = []
    if by_module:
        mods = [rf"{m}\.(?:{'|'.join(sorted(cs))})" for m, cs in sorted(by_module.items())]
        parts.append((mods[0] if len(mods) == 1 else "(?:" + "|".join(mods) + ")") + "/")
    parts += [rf"{m}\.{c}/(?:{'|'.join(sorted(ts))})$" for (m, c), ts in sorted(split.items())]
    if not parts:
        return "^$"  # matches no test line
    return "^" + (parts[0] if len(parts) == 1 else "(?:" + "|".join(parts) + ")")


def list_from_helper(data):
    """"Module.Class/method" lines from swiftpm-xctest-helper's JSON (nested {"name", "tests"} suites, tests are
    leaves without "tests"), in its order: the order `swift test list` prints them in."""
    def walk(node):
        for child in node.get("tests", []):
            if "tests" in child:
                yield from walk(child)
            else:
                yield f"{node['name']}/{child['name']}"
    return list(walk(data))


def selectors(lines, regex, skip=None):
    """The tests of `lines` the shard regex matches and `skip` does not, deduplicated in list order: what
    `swift test --filter regex --skip skip` runs (SwiftPM searches both regexes in "Module.Class/method")."""
    rx = re.compile(regex)
    sk = re.compile(skip) if skip else None
    out = []
    for s in dict.fromkeys(line.strip() for line in lines):
        if TEST_LINE.match(s) and rx.search(s) and not (sk and sk.search(s)):
            out.append(s)
    return out


def check(lines, timings, test_timings, count, skip=None):
    """Problems (empty when sound) with the N-way partition of the listed tests."""
    problems = []
    stripped = [s.strip() for s in lines]
    # A listed test the parser cannot read (a nested class "M.Outer.Inner/t", a Swift Testing "M/f()") would be in no
    # shard and never run: fail on it instead.
    problems += [f"unparsed test line {s!r}" for s in stripped if NESTED_LINE.match(s) and not TEST_LINE.match(s)]
    tests = parse_list(stripped)
    shards = partition(tests, timings, test_timings, count)
    owner = {}
    for i, (_, members) in enumerate(shards, 1):
        for u in members:
            owner.setdefault(u, []).append(i)
    for u, where in owner.items():
        if len(where) != 1:
            problems.append(f"unit {u} in shards {where}")
    regexes = [re.compile(shard_regex(members)) for _, members in shards]
    for m, c, t in tests:
        own = sorted(set(owner.get((m, c, None), []) + owner.get((m, c, t), [])))
        hit = [i for i, rx in enumerate(regexes, 1) if rx.search(f"{m}.{c}/{t}")]
        if len(own) != 1 or hit != own:
            problems.append(f"{m}.{c}/{t} owned by shards {own}, matched by {hit}")
    if skip is not None:
        sk = re.compile(skip)
        picked = {}
        for i, (_, members) in enumerate(shards, 1):
            for s in selectors(stripped, shard_regex(members), skip):
                picked.setdefault(s, []).append(i)
        for m, c, t in tests:
            s = f"{m}.{c}/{t}"
            want = [] if sk.search(s) else [owner.get((m, c, None), owner.get((m, c, t), [None]))[0]]
            if picked.get(s, []) != want:
                problems.append(f"{s} selected by shards {picked.get(s, [])}, expected {want}")
    return problems


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    t = sub.add_parser("timings")
    t.add_argument("log")
    t.add_argument("--out")
    t.add_argument("--tests-out")
    li = sub.add_parser("list")
    li.add_argument("json")
    li.add_argument("--out")
    p = sub.add_parser("plan")
    p.add_argument("--list", required=True)
    p.add_argument("--timings", required=True)
    p.add_argument("--test-timings", required=True)
    p.add_argument("--count", type=int, required=True)
    p.add_argument("--index", type=int)
    p.add_argument("--summary")
    p.add_argument("--check", action="store_true")
    p.add_argument("--skip", help="regex of tests no shard runs (swift test --skip)")
    p.add_argument("--selectors", help="write the shard's comma-joined xctest -XCTest argument here")
    a = ap.parse_args(argv)

    if a.cmd == "list":
        with open(a.json, encoding="utf-8") as f:
            lines = list_from_helper(json.load(f))
        if not lines:
            print(f"::error::no tests in {a.json}", file=sys.stderr)
            return 1
        text = "".join(f"{line}\n" for line in lines)
        if a.out:
            with open(a.out, "w", encoding="utf-8") as f:
                f.write(text)
        else:
            sys.stdout.write(text)
        return 0

    if a.cmd == "timings":
        with open(a.log, encoding="utf-8", errors="replace") as f:
            lines = f.read().splitlines()
        classes = parse_timings(lines)
        for data, path, what in ((classes, a.out, "classes"), (parse_test_timings(lines, classes), a.tests_out, "tests")):
            if what == "tests" and not path:
                continue
            text = json.dumps(data, indent=1, sort_keys=True) + "\n"
            if path:
                with open(path, "w", encoding="utf-8") as f:
                    f.write(text)
            else:
                sys.stdout.write(text)
            print(f"{len(data)} {what}, {sum(data.values()):.1f} s", file=sys.stderr)
        return 0

    with open(a.list, encoding="utf-8", errors="replace") as f:
        lines = f.read().splitlines()
    with open(a.timings, encoding="utf-8") as f:
        timings = json.load(f)
    with open(a.test_timings, encoding="utf-8") as f:
        test_timings = json.load(f)
    tests = parse_list(lines)
    if not tests:
        print(f"::error::no Module.Class/test lines in {a.list}", file=sys.stderr)
        return 1
    if a.count < 1:
        print("::error::--count must be >= 1", file=sys.stderr)
        return 2
    if a.check:
        problems = check(lines, timings, test_timings, a.count, a.skip)
        for msg in problems[:50]:
            print(f"::error::shard plan: {msg}", file=sys.stderr)
        if problems:
            return 1
        print(f"shard plan ok: {len(tests)} tests in exactly one of {a.count} shards")
        return 0
    if a.index is None or not 1 <= a.index <= a.count:
        print("::error::--index must be in 1..--count", file=sys.stderr)
        return 2
    load, members = partition(tests, timings, test_timings, a.count)[a.index - 1]
    regex = shard_regex(members)
    if a.selectors:
        picked = selectors(lines, regex, a.skip)
        if not picked:
            print(f"::error::shard {a.index} selects no test", file=sys.stderr)
            return 1
        with open(a.selectors, "w", encoding="utf-8") as f:
            f.write(",".join(picked))
    if a.summary:
        whole = [c for _, c, t in members if t is None]
        split = sorted({c for _, c, t in members if t is not None})
        n_split = sum(1 for _, _, t in members if t is not None)
        unknown = sum(1 for c in whole if c not in timings)
        with open(a.summary, "w", encoding="utf-8") as f:
            f.write(
                f"Shard {a.index}/{a.count}: {len(whole)} whole classes"
                f" ({unknown} without a timing, median weight)"
                + (f" + {n_split} methods of {', '.join(split)}" if split else "")
                + f", estimated {load / 1000:.1f} s, filter {len(regex)} chars\n"
            )
    print(regex)
    return 0


if __name__ == "__main__":
    sys.exit(main())
