#!/usr/bin/env python3
"""Self-test for test_shards.py (#2244): python3 -I -B scripts/ci/test_shards_test.py"""

import contextlib
import io
import json
import os
import random
import re
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import test_shards as ts  # noqa: E402

TIMINGS = {"Big": 500.0, "Mid": 120.0, "Foo": 30.0, "FooBar": 25.0, "Small": 1.0, "Tiny": 0.1}
CLASSES = ["Big", "Mid", "Foo", "FooBar", "Small", "Tiny", "NewOne", "NewTwo", "Zeta"]
LIST = [f"ProsperAppTests.{c}/test{m}" for c in CLASSES for m in ("Alpha", "Beta")] + [
    "Building for debugging...",
    "[3/3] Compiling ProsperAppTests Foo.swift",
]

LOG = """\
2026-11-30T16:15:28.4246630Z Test Suite 'Selected tests' started at 2026-11-30 16:15:28.412.
2026-11-30T16:15:28.4366230Z Test Suite 'ProsperPackageTests.xctest' started at 2026-11-30 16:15:28.414.
2026-11-30T16:15:28.4367150Z Test Suite 'Foo' started at 2026-11-30 16:15:28.414.
2026-11-30T16:15:28.5109460Z Test Suite 'Foo' passed at 2026-11-30 16:15:28.437.
2026-11-30T16:15:28.5254810Z 	 Executed 3 tests, with 0 failures (0 unexpected) in 0.021 (0.023) seconds
2026-11-30T16:15:28.4367150Z Test Suite 'FooBar' started at 2026-11-30 16:15:28.414.
some test output in between
2026-11-30T16:34:57.2734260Z Test Suite 'FooBar' failed at 2026-11-30 16:34:57.273.
2026-11-30T16:34:57.2737090Z 	 Executed 719 tests, with 7 tests skipped and 1 failure (0 unexpected) in 523.688 (523.875) seconds
2026-11-30T16:54:21.8072070Z Test Suite 'ProsperPackageTests.xctest' failed at 2026-11-30 16:54:21.803.
2026-11-30T16:54:21.8072070Z 	 Executed 10086 tests, with 139 tests skipped and 1 failure (0 unexpected) in 2331.0 (2332.0) seconds
2026-11-30T16:54:21.8098800Z Test Suite 'Selected tests' failed at 2026-11-30 16:54:21.807.
2026-11-30T16:54:21.8098800Z 	 Executed 10086 tests, with 139 tests skipped and 1 failure (0 unexpected) in 2331.0 (2332.0) seconds
Test Suite 'All tests' passed at 2026-11-30 16:54:21.807.
	 Executed 1 test, with 0 failures (0 unexpected) in 1.0 (1.0) seconds
"""


def classes_of(list_lines):
    return ts.parse_list(list_lines)


class PartitionTests(unittest.TestCase):
    def test_every_class_exactly_once_for_n_1_to_6(self):
        classes = classes_of(LIST)
        self.assertEqual(len(classes), len(CLASSES))
        for n in range(1, 7):
            shards = ts.partition(classes, TIMINGS, n)
            self.assertEqual(len(shards), n)
            flat = [mc for _, members in shards for mc in members]
            self.assertEqual(sorted(flat), sorted(classes), f"N={n}")
            self.assertEqual(len(flat), len(set(flat)), f"N={n}")
            self.assertEqual(ts.check(LIST, classes, TIMINGS, n), [], f"N={n}")

    def test_deterministic_across_runs_and_input_order(self):
        want = [ts.partition(classes_of(LIST), TIMINGS, n) for n in range(1, 7)]
        rng = random.Random(2244)
        for _ in range(20):
            shuffled = LIST[:]
            rng.shuffle(shuffled)
            got = [ts.partition(classes_of(shuffled), TIMINGS, n) for n in range(1, 7)]
            self.assertEqual(got, want)
            # The raw (unsorted, duplicated) class list gives the same answer too.
            raw = [(m, c) for m, c in reversed(classes_of(shuffled)) for _ in range(2)]
            self.assertEqual(ts.partition(raw, TIMINGS, 4), want[3])

    def test_unknown_classes_get_median_weight_and_a_shard(self):
        shards = ts.partition(classes_of(LIST), TIMINGS, 3)
        placed = {c for _, members in shards for _, c in members}
        for c in ("NewOne", "NewTwo", "Zeta"):
            self.assertIn(c, placed)
        # Median of 6 timings (tenths sorted: 1 10 250 300 1200 5000) -> index 3 = 30.0 s.
        self.assertEqual(ts.median_tenths(TIMINGS), 300)
        self.assertEqual(sum(load for load, _ in shards), 6761 + 3 * 300)

    def test_heaviest_class_alone_sets_the_floor(self):
        shards = ts.partition(classes_of(LIST), TIMINGS, 2)
        big = [s for s in shards if ("ProsperAppTests", "Big") in s[1]][0]
        self.assertEqual(big[0], 5000)

    def test_check_flags_a_lost_class(self):
        classes = classes_of(LIST)
        orig = ts.partition
        try:
            ts.partition = lambda cl, t, n: [(0, [mc for mc in sorted(cl) if mc[1] != "Zeta"])] + [(0, [])] * (n - 1)
            problems = ts.check(LIST, classes, TIMINGS, 2)
        finally:
            ts.partition = orig
        self.assertTrue(any("Zeta" in p for p in problems), problems)

    def test_check_flags_test_ids_it_cannot_shard(self):
        # A Swift Testing id and a nested class would be in no shard: check must say so.
        odd = ["ProsperAppTests/freeFunc()", "ProsperAppTests.Outer.Inner/testX"]
        problems = ts.check(LIST + odd, classes_of(LIST), TIMINGS, 2)
        self.assertEqual(sorted(p for p in problems if "unparsed" in p),
                         sorted(f"unparsed test line {o!r}" for o in odd), problems)


class RegexTests(unittest.TestCase):
    def test_regex_matches_exactly_its_classes(self):
        classes = classes_of(LIST)
        tests = [line for line in LIST if ts.TEST_LINE.match(line)]
        for n in range(1, 7):
            for _, members in ts.partition(classes, TIMINGS, n):
                rx = re.compile(ts.shard_regex(members))
                own = {c for _, c in members}
                for t in tests:
                    self.assertEqual(bool(rx.search(t)), t.split(".")[1].split("/")[0] in own, (n, t, rx.pattern))

    def test_prefix_class_names_do_not_leak(self):
        rx = re.compile(ts.shard_regex([("ProsperAppTests", "Foo")]))
        self.assertEqual(rx.pattern, r"^ProsperAppTests\.(?:Foo)/")
        self.assertTrue(rx.search("ProsperAppTests.Foo/testAlpha"))
        self.assertFalse(rx.search("ProsperAppTests.FooBar/testAlpha"))
        self.assertFalse(rx.search("OtherTests.Foo/testAlpha"))
        self.assertFalse(rx.search("XProsperAppTests.Foo/testAlpha"))
        rx2 = re.compile(ts.shard_regex([("ProsperAppTests", "FooBar")]))
        self.assertFalse(rx2.search("ProsperAppTests.Foo/testAlpha"))
        self.assertTrue(rx2.search("ProsperAppTests.FooBar/testAlpha"))

    def test_two_modules(self):
        rx = re.compile(ts.shard_regex([("B", "Y"), ("A", "X")]))
        self.assertEqual(rx.pattern, r"^(?:A\.(?:X)|B\.(?:Y))/")
        self.assertTrue(rx.search("A.X/t") and rx.search("B.Y/t"))
        self.assertFalse(rx.search("A.Y/t") or rx.search("B.X/t"))

    def test_empty_shard_matches_nothing(self):
        rx = re.compile(ts.shard_regex([]))
        self.assertFalse(any(rx.search(t) for t in LIST))


class TimingsTests(unittest.TestCase):
    def test_parse_excerpt(self):
        got = ts.parse_timings(LOG.splitlines())
        self.assertEqual(got, {"Foo": 0.0, "FooBar": 523.7})


class CliTests(unittest.TestCase):
    def test_plan_and_check_end_to_end(self):
        with tempfile.TemporaryDirectory() as d:
            lst, tim, summ = (os.path.join(d, n) for n in ("list.txt", "t.json", "s.txt"))
            with open(lst, "w") as f:
                f.write("\n".join(LIST) + "\n")
            with open(tim, "w") as f:
                json.dump(TIMINGS, f)
            base = ["plan", "--list", lst, "--timings", tim, "--count", "3"]
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                self.assertEqual(ts.main(base + ["--check"]), 0)
                self.assertEqual(ts.main(base + ["--index", "1", "--summary", summ]), 0)
                self.assertEqual(ts.main(base + ["--index", "4"]), 2)
            self.assertIn(r"^ProsperAppTests\.(?:Big)/", out.getvalue().splitlines())
            with open(summ) as f:
                self.assertIn("Shard 1/3:", f.read())


if __name__ == "__main__":
    unittest.main(verbosity=2)
