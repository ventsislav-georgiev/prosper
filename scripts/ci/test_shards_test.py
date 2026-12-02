#!/usr/bin/env python3
"""Self-test for test_shards.py (#2244, #2247): python3 -I -B scripts/ci/test_shards_test.py"""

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
# Big is over half the per-shard mean at every N, so it is always split by method; Mid splits from N=4 on and
# has no per-test rows (its methods weigh the per-test median). testNew is a method new since the timings.
TEST_TIMINGS = {"Big/testFoo": 200.0, "Big/testFooBar": 150.0, "Big/testAlpha": 100.0, "Big/testBeta": 50.0}
CLASSES = ["Big", "Mid", "Foo", "FooBar", "Small", "Tiny", "NewOne", "NewTwo", "Zeta"]
LIST = [f"ProsperAppTests.{c}/test{m}" for c in CLASSES for m in ("Alpha", "Beta")] + [
    "ProsperAppTests.Big/testFoo",
    "ProsperAppTests.Big/testFooBar",
    "ProsperAppTests.Big/testNew",
    "Building for debugging...",
    "[3/3] Compiling ProsperAppTests Foo.swift",
]
TESTS = [line for line in LIST if line.startswith("ProsperAppTests.")]

LOG = """\
2026-11-30T16:15:28.4246630Z Test Suite 'Selected tests' started at 2026-11-30 16:15:28.412.
2026-11-30T16:15:28.4366230Z Test Suite 'ProsperPackageTests.xctest' started at 2026-11-30 16:15:28.414.
2026-11-30T16:15:28.4367150Z Test Suite 'Foo' started at 2026-11-30 16:15:28.414.
2026-11-30T16:15:28.4575700Z Test Case '-[ProsperAppTests.Foo testA]' passed (0.021 seconds).
2026-11-30T16:15:28.5109460Z Test Suite 'Foo' passed at 2026-11-30 16:15:28.437.
2026-11-30T16:15:28.5254810Z 	 Executed 3 tests, with 0 failures (0 unexpected) in 0.021 (0.023) seconds
2026-11-30T16:15:28.4367150Z Test Suite 'FooBar' started at 2026-11-30 16:15:28.414.
some test output in between
2026-11-30T16:15:29.0000000Z Test Case '-[ProsperAppTests.FooBar testSlow]' started.
2026-11-30T16:34:57.0000000Z Test Case '-[ProsperAppTests.FooBar testSlow]' passed (523.012 seconds).
2026-11-30T16:34:57.1000000Z Test Case '-[ProsperAppTests.FooBar testFast]' passed (0.049 seconds).
2026-11-30T16:34:57.2000000Z Test Case '-[ProsperAppTests.FooBar testEdge]' skipped (0.051 seconds).
2026-11-30T16:34:57.2700000Z Test Case '-[ProsperAppTests.FooBar testTwice]' failed (0.612 seconds).
2026-11-30T16:34:57.2734260Z Test Suite 'FooBar' failed at 2026-11-30 16:34:57.273.
2026-11-30T16:34:57.2737090Z 	 Executed 719 tests, with 7 tests skipped and 1 failure (0 unexpected) in 523.688 (523.875) seconds
2026-11-30T16:54:21.8072070Z Test Suite 'ProsperPackageTests.xctest' failed at 2026-11-30 16:54:21.803.
2026-11-30T16:54:21.8072070Z 	 Executed 10086 tests, with 139 tests skipped and 1 failure (0 unexpected) in 2331.0 (2332.0) seconds
2026-11-30T16:54:21.8098800Z Test Suite 'Selected tests' failed at 2026-11-30 16:54:21.807.
2026-11-30T16:54:21.8098800Z 	 Executed 10086 tests, with 139 tests skipped and 1 failure (0 unexpected) in 2331.0 (2332.0) seconds
2026-11-30T16:54:25.5283020Z Test Case '-[ProsperAppTests.FooBar testTwice]' failed (0.612 seconds).
Test Suite 'All tests' passed at 2026-11-30 16:54:21.807.
	 Executed 1 test, with 0 failures (0 unexpected) in 1.0 (1.0) seconds
"""


def plan(n, lines=LIST, test_timings=TEST_TIMINGS):
    return ts.partition(ts.parse_list(lines), TIMINGS, test_timings, n)


def shards_matching(shards, test_id):
    return [i for i, (_, members) in enumerate(shards, 1) if re.search(ts.shard_regex(members), test_id)]


class PartitionTests(unittest.TestCase):
    def test_every_test_exactly_once_for_n_1_to_6(self):
        tests = ts.parse_list(LIST)
        self.assertEqual(len(tests), len(TESTS))
        for n in range(1, 7):
            shards = plan(n)
            self.assertEqual(len(shards), n)
            for t in TESTS:
                self.assertEqual(len(shards_matching(shards, t)), 1, (n, t))
            units = [u for _, members in shards for u in members]
            self.assertEqual(len(units), len(set(units)), f"N={n}")
            self.assertEqual(ts.check(LIST, TIMINGS, TEST_TIMINGS, n), [], f"N={n}")

    def test_deterministic_across_runs_and_input_order(self):
        want = [plan(n) for n in range(1, 7)]
        rng = random.Random(2247)
        for _ in range(20):
            shuffled = LIST[:]
            rng.shuffle(shuffled)
            self.assertEqual([plan(n, shuffled) for n in range(1, 7)], want)
            self.assertEqual([ts.shard_regex(m) for _, m in plan(5, shuffled)], [ts.shard_regex(m) for _, m in want[4]])
            # The raw (unsorted, duplicated) test list gives the same answer too.
            raw = [t for t in reversed(ts.parse_list(shuffled)) for _ in range(2)]
            self.assertEqual(ts.partition(raw, TIMINGS, TEST_TIMINGS, 4), want[3])

    def test_heavy_class_is_split_across_shards(self):
        shards = plan(2)
        where = {u[2]: i for i, (_, members) in enumerate(shards, 1) for u in members if u[1] == "Big"}
        self.assertEqual(sorted(where), ["testAlpha", "testBeta", "testFoo", "testFooBar", "testNew"])
        self.assertEqual(sorted(set(where.values())), [1, 2])
        # LPT by the per-test seconds: testFoo (200) and testFooBar (150) open the two shards.
        self.assertNotEqual(where["testFoo"], where["testFooBar"])
        # The 500 s class no longer sets the floor: total 766.1 s, best possible 383 s.
        self.assertLess(max(load for load, _ in shards), 400_000)

    def test_light_classes_stay_whole(self):
        for n in range(1, 7):
            for _, members in plan(n):
                for m, c, t in members:
                    if c not in ("Big", "Mid"):
                        self.assertIsNone(t, (n, c))
        # Mid (120 s) splits only once it is above half the per-shard mean: 766.1 / 4 * 0.5 = 95.8 at N=4.
        mid_split = {n: any(u[1] == "Mid" and u[2] for _, ms in plan(n) for u in ms) for n in range(1, 7)}
        self.assertEqual(mid_split, {1: False, 2: False, 3: False, 4: True, 5: True, 6: True})

    def test_new_method_in_a_split_class_lands_in_exactly_one_shard(self):
        for n in range(1, 7):
            shards = plan(n)
            self.assertEqual(len(shards_matching(shards, "ProsperAppTests.Big/testNew")), 1, n)
            owners = [i for i, (_, members) in enumerate(shards, 1) if ("ProsperAppTests", "Big", "testNew") in members]
            self.assertEqual(owners, shards_matching(shards, "ProsperAppTests.Big/testNew"), n)

    def test_unknown_classes_and_methods_get_the_medians(self):
        units = dict((u, w) for w, u in ts.units(ts.parse_list(LIST), TIMINGS, TEST_TIMINGS, 2))
        # Class median of 6 timings (sorted: 0.1 1 25 30 120 500) -> index 3 = 30 s.
        for c in ("NewOne", "NewTwo", "Zeta"):
            self.assertEqual(units[("ProsperAppTests", c, None)], 30_000)
        # Per-test median over the 21 listed tests: 17 without a row count at OMITTED_MS -> OMITTED_MS.
        self.assertEqual(units[("ProsperAppTests", "Big", "testNew")], ts.OMITTED_MS)
        self.assertEqual(units[("ProsperAppTests", "Big", "testFoo")], 200_000)
        # With most listed tests timed, the median follows them.
        timed = {f"{c}/test{m}": 2.0 for c in CLASSES for m in ("Alpha", "Beta")}
        units = dict((u, w) for w, u in ts.units(ts.parse_list(LIST), TIMINGS, timed, 2))
        self.assertEqual(units[("ProsperAppTests", "Big", "testNew")], 2000)

    def test_check_flags_a_lost_test(self):
        orig = ts.partition
        try:
            ts.partition = lambda tests, t, tt, n: [(0, [u for u in orig(tests, t, tt, 1)[0][1] if u[2] != "testNew"])] + [(0, [])] * (n - 1)
            problems = ts.check(LIST, TIMINGS, TEST_TIMINGS, 2)
        finally:
            ts.partition = orig
        self.assertEqual(problems, ["ProsperAppTests.Big/testNew owned by shards [], matched by []"])

    def test_check_flags_a_regex_that_leaks(self):
        orig = ts.shard_regex
        try:
            ts.shard_regex = lambda members: orig(members).replace("$", "")  # drop the end anchor
            problems = ts.check(LIST, TIMINGS, TEST_TIMINGS, 6)
        finally:
            ts.shard_regex = orig
        self.assertTrue(any(p.startswith("ProsperAppTests.Big/testFooBar owned by") for p in problems), problems)

    def test_check_flags_test_ids_it_cannot_shard(self):
        # A Swift Testing id, a nested class and an id with "()" would be in no shard: check must say so.
        odd = ["ProsperAppTests/freeFunc()", "ProsperAppTests.Outer.Inner/testX", "ProsperAppTests.Big/testFoo()"]
        problems = ts.check(LIST + odd, TIMINGS, TEST_TIMINGS, 2)
        self.assertEqual(sorted(problems), sorted(f"unparsed test line {o!r}" for o in odd), problems)


    def test_check_with_skip_passes_and_flags_a_selector_bug(self):
        skip = r"Foo/testAlpha|/testBeta$"
        for n in range(1, 7):
            self.assertEqual(ts.check(LIST, TIMINGS, TEST_TIMINGS, n, skip), [], f"N={n}")
        orig = ts.selectors
        try:
            ts.selectors = lambda lines, regex, skip=None: orig(lines, regex, None)  # skip ignored
            problems = ts.check(LIST, TIMINGS, TEST_TIMINGS, 3, skip)
        finally:
            ts.selectors = orig
        self.assertIn("ProsperAppTests.Foo/testAlpha selected by shards", "\n".join(problems))


class SelectorTests(unittest.TestCase):
    def test_list_from_helper_json(self):
        data = {"name": "All Tests", "tests": [{"name": "ProsperPackageTests.xctest", "tests": [
            {"name": "ProsperAppTests.Zed", "tests": [{"name": "testB"}, {"name": "testA"}]},
            {"name": "ProsperAppTests.Alpha", "tests": [{"name": "testOne"}]},
            {"name": "ProsperAppTests.Empty", "tests": []}]}]}
        self.assertEqual(ts.list_from_helper(data),
                         ["ProsperAppTests.Zed/testB", "ProsperAppTests.Zed/testA", "ProsperAppTests.Alpha/testOne"])

    def test_selectors_are_the_regex_matches_minus_skip_in_list_order(self):
        regex = ts.shard_regex([("ProsperAppTests", "Foo", None), ("ProsperAppTests", "Big", "testFoo")])
        got = ts.selectors(LIST + ["ProsperAppTests.Foo/testAlpha"], regex, r"Foo/testBeta")
        self.assertEqual(got, ["ProsperAppTests.Foo/testAlpha", "ProsperAppTests.Big/testFoo"])
        self.assertEqual(ts.selectors(LIST, regex), ["ProsperAppTests.Foo/testAlpha", "ProsperAppTests.Foo/testBeta",
                                                     "ProsperAppTests.Big/testFoo"])


class RegexTests(unittest.TestCase):
    def test_regex_matches_exactly_its_tests(self):
        for n in range(1, 7):
            for _, members in plan(n):
                rx = re.compile(ts.shard_regex(members))
                for t in TESTS:
                    m, c, meth = ts.TEST_LINE.match(t).groups()
                    own = (m, c, None) in members or (m, c, meth) in members
                    self.assertEqual(bool(rx.search(t)), own, (n, t, rx.pattern))

    def test_prefix_class_names_do_not_leak(self):
        rx = re.compile(ts.shard_regex([("ProsperAppTests", "Foo", None)]))
        self.assertEqual(rx.pattern, r"^ProsperAppTests\.(?:Foo)/")
        self.assertTrue(rx.search("ProsperAppTests.Foo/testAlpha"))
        self.assertFalse(rx.search("ProsperAppTests.FooBar/testAlpha"))
        self.assertFalse(rx.search("OtherTests.Foo/testAlpha"))
        self.assertFalse(rx.search("XProsperAppTests.Foo/testAlpha"))
        rx2 = re.compile(ts.shard_regex([("ProsperAppTests", "FooBar", None)]))
        self.assertFalse(rx2.search("ProsperAppTests.Foo/testAlpha"))
        self.assertTrue(rx2.search("ProsperAppTests.FooBar/testAlpha"))

    def test_method_prefix_does_not_leak(self):
        rx = re.compile(ts.shard_regex([("ProsperAppTests", "Big", "testFoo")]))
        self.assertEqual(rx.pattern, r"^ProsperAppTests\.Big/(?:testFoo)$")
        self.assertTrue(rx.search("ProsperAppTests.Big/testFoo"))
        self.assertFalse(rx.search("ProsperAppTests.Big/testFooBar"))
        self.assertFalse(rx.search("ProsperAppTests.Big/xtestFoo"))
        self.assertFalse(rx.search("ProsperAppTests.BigX/testFoo"))
        rx2 = re.compile(ts.shard_regex([("ProsperAppTests", "Big", "testFooBar")]))
        self.assertFalse(rx2.search("ProsperAppTests.Big/testFoo"))
        # In the real plan the two land in different shards (N=2) and each test matches one shard only.
        shards = plan(2)
        self.assertNotEqual(shards_matching(shards, "ProsperAppTests.Big/testFoo"), shards_matching(shards, "ProsperAppTests.Big/testFooBar"))

    def test_whole_classes_and_split_methods_in_one_regex(self):
        rx = re.compile(ts.shard_regex([("A", "X", None), ("B", "Y", None), ("A", "Big", "testB"), ("A", "Big", "testA")]))
        self.assertEqual(rx.pattern, r"^(?:(?:A\.(?:X)|B\.(?:Y))/|A\.Big/(?:testA|testB)$)")
        self.assertTrue(rx.search("A.X/anything") and rx.search("B.Y/t") and rx.search("A.Big/testA"))
        self.assertFalse(rx.search("A.Y/t") or rx.search("A.Big/testC") or rx.search("A.Big/testAB"))

    def test_two_modules(self):
        rx = re.compile(ts.shard_regex([("B", "Y", None), ("A", "X", None)]))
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

    def test_parse_test_excerpt(self):
        lines = LOG.splitlines()
        # testFast (< 0.05 s) left out; testTwice reported twice counts once; Foo is under 2% of the suite.
        self.assertEqual(ts.parse_test_timings(lines, ts.parse_timings(lines)),
                         {"FooBar/testEdge": 0.1, "FooBar/testSlow": 523.0, "FooBar/testTwice": 0.6})


class CliTests(unittest.TestCase):
    def test_plan_and_check_end_to_end(self):
        with tempfile.TemporaryDirectory() as d:
            lst, tim, ttim, summ = (os.path.join(d, n) for n in ("list.txt", "t.json", "tt.json", "s.txt"))
            with open(lst, "w") as f:
                f.write("\n".join(LIST) + "\n")
            with open(tim, "w") as f:
                json.dump(TIMINGS, f)
            with open(ttim, "w") as f:
                json.dump(TEST_TIMINGS, f)
            base = ["plan", "--list", lst, "--timings", tim, "--test-timings", ttim, "--count", "3"]
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                self.assertEqual(ts.main(base + ["--check"]), 0)
                self.assertEqual(ts.main(base + ["--index", "1", "--summary", summ]), 0)
                self.assertEqual(ts.main(base + ["--index", "4"]), 2)
            self.assertIn("shard plan ok: 21 tests in exactly one of 3 shards", out.getvalue())
            regex = out.getvalue().splitlines()[1]
            self.assertTrue(regex.startswith("^") and "Big/(?:" in regex, regex)
            with open(summ) as f:
                self.assertRegex(f.read(), r"^Shard 1/3: \d+ whole classes \(\d+ without a timing, median weight\) \+ \d+ methods of Big, estimated")

    def test_list_then_selectors_end_to_end(self):
        with tempfile.TemporaryDirectory() as d:
            hj, lst, tim, ttim = (os.path.join(d, n) for n in ("h.json", "list.txt", "t.json", "tt.json"))
            tests = [line.split(".", 1)[1].split("/") for line in TESTS]
            classes = {}
            for c, m in tests:
                classes.setdefault(c, []).append({"name": m})
            with open(hj, "w") as f:
                json.dump({"name": "All Tests", "tests": [{"name": "B.xctest", "tests": [
                    {"name": f"ProsperAppTests.{c}", "tests": ms} for c, ms in classes.items()]}]}, f)
            with open(tim, "w") as f:
                json.dump(TIMINGS, f)
            with open(ttim, "w") as f:
                json.dump(TEST_TIMINGS, f)
            out = io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(ts.main(["list", hj, "--out", lst]), 0)
                base = ["plan", "--list", lst, "--timings", tim, "--test-timings", ttim, "--count", "3", "--skip", "Tiny/"]
                self.assertEqual(ts.main(base + ["--check"]), 0)
                picked = []
                for i in (1, 2, 3):
                    sel = os.path.join(d, f"sel{i}")
                    self.assertEqual(ts.main(base + ["--index", str(i), "--selectors", sel]), 0)
                    with open(sel) as f:
                        picked += f.read().split(",")
            with open(lst) as f:
                self.assertEqual(sorted(f.read().split()), sorted(TESTS))
            self.assertEqual(sorted(picked), sorted(t for t in TESTS if "Tiny/" not in t))
            with open(hj, "w") as f:
                json.dump({"name": "All Tests", "tests": []}, f)
            with contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(ts.main(["list", hj, "--out", lst]), 1)

    def test_timings_writes_both_files(self):
        with tempfile.TemporaryDirectory() as d:
            log, cls, tests = (os.path.join(d, n) for n in ("job.log", "c.json", "t.json"))
            with open(log, "w") as f:
                f.write(LOG)
            with contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(ts.main(["timings", log, "--out", cls, "--tests-out", tests]), 0)
            with open(cls) as f:
                self.assertEqual(json.load(f), {"Foo": 0.0, "FooBar": 523.7})
            with open(tests) as f:
                self.assertEqual(sorted(json.load(f)), ["FooBar/testEdge", "FooBar/testSlow", "FooBar/testTwice"])

    def test_committed_timing_files_pair_up(self):
        # test.yml plans from test-*, heavy.yml (#2283) from heavy-*: each per-test file only holds methods of
        # classes in its own class file, every value a non-negative number of seconds.
        here = os.path.dirname(os.path.abspath(__file__))
        for classes, methods in (("test-timings.json", "test-method-timings.json"),
                                 ("heavy-timings.json", "heavy-method-timings.json")):
            with open(os.path.join(here, classes)) as f:
                cls = json.load(f)
            with open(os.path.join(here, methods)) as f:
                per = json.load(f)
            self.assertTrue(cls and per, classes)
            for v in list(cls.values()) + list(per.values()):
                self.assertIsInstance(v, (int, float))
                self.assertGreaterEqual(v, 0)
            self.assertEqual([k for k in per if k.split("/")[0] not in cls], [], methods)


if __name__ == "__main__":
    unittest.main(verbosity=2)
