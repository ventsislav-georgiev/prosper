"""Self-check of run.py --plan --since over a scratch git repo: /usr/bin/python3 -I scripts/mutants/test_plan.py"""
import contextlib
import glob
import io
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
import unittest.mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run


def setUpModule():
    os.environ.pop("GITHUB_STEP_SUMMARY", None)  # made-up plans do not belong in the CI job's summary


def pin_estimates(test):
    """The made-up budgets are worked out at these; RealRotation uses the real ones."""
    for name in ("EST_LIST", "EST_MUTANT"):
        pinned = unittest.mock.patch.object(run, name, 120)
        pinned.start()
        test.addCleanup(pinned.stop)


class SincePlan(unittest.TestCase):
    def setUp(self):
        pin_estimates(self)
        rotation = unittest.mock.patch.object(run, "ROTATION", 42)  # these rows count in it, whatever the real one is
        rotation.start()
        self.addCleanup(rotation.stop)
        self.tmp = tempfile.TemporaryDirectory(dir=os.environ.get("MUT_SCRATCH"))
        self.r = self.tmp.name
        for rel, body in {
            "app/Sources/A.swift": "a", "app/Sources/B.swift": "b", "app/Sources/C.swift": "c",
            "app/Tests/FooTests.swift": "final class FooTests {}", "app/Tests/BarTests.swift": "class BarTests {}",
            "app/Tests/CTests.swift": "class CTests {}",
        }.items():
            self.w(rel, body)
        for n, f, flt in ((1, "A", "FooTests"), (2, "B", "BarTests/testX"), (3, "C", "CTests")):
            self.w(f"scripts/mutants/lists/{n}.json", json.dumps({"entry": n, "filter": flt, "mutants": [
                {"name": "m", "file": f"app/Sources/{f}.swift", "old": "x", "new": "y", "expect": "killed"}]}))
        self.git("init", "-q")
        self.git("add", "-A")
        self.git("-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "base")
        self.base = self.git("rev-parse", "HEAD").stdout.strip()

    def tearDown(self):
        self.tmp.cleanup()

    def w(self, rel, body):
        p = os.path.join(self.r, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        open(p, "w").write(body)

    def git(self, *a):
        return subprocess.run(["git", "-C", self.r] + list(a), capture_output=True, text=True, check=True)

    def commit(self, rel, body):
        self.w(rel, body)
        self.git("add", "-A")
        self.git("-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "c")

    def kept(self, since):
        m = run.plan("*.json", 2, self.r, since)
        return sorted(os.path.basename(p) for j in m["include"] for p in j["lists"].split())

    def test_mutant_file_keeps_its_list(self):
        self.commit("app/Sources/A.swift", "a2")
        self.assertEqual(self.kept(self.base), ["1.json"])

    def test_filter_class_test_file_keeps_its_list(self):
        self.commit("app/Tests/BarTests.swift", "class BarTests { }")
        self.assertEqual(self.kept(self.base), ["2.json"])

    def test_list_json_keeps_itself(self):
        p = os.path.join(self.r, "scripts/mutants/lists/3.json")
        self.commit("scripts/mutants/lists/3.json", open(p).read() + "\n")
        self.assertEqual(self.kept(self.base), ["3.json"])

    def test_untouched_dropped_and_none_means_zero(self):
        self.commit("README.md", "x")
        m = run.plan("*.json", 2, self.r, self.base)
        self.assertEqual(m, {"include": []})

    def test_unknown_rev_keeps_all(self):
        self.assertEqual(self.kept("0" * 40), ["1.json", "2.json", "3.json"])

    def test_no_since_keeps_all(self):
        self.assertEqual(self.kept(None), ["1.json", "2.json", "3.json"])

    def test_common_guard_class_change_keeps_no_list(self):
        for n in range(4, 4 + run.COMMON):  # GuardTests named by COMMON + 1 lists with 2.json's BarTests
            self.w(f"scripts/mutants/lists/{n}.json", json.dumps({"entry": n, "filter": "GuardTests", "mutants": [
                {"name": "m", "file": "app/Sources/A.swift", "old": "x", "new": "y", "expect": "killed"}]}))
        self.w("scripts/mutants/lists/2.json", json.dumps({"entry": 2, "filter": "BarTests/testX|GuardTests", "mutants": [
            {"name": "m", "file": "app/Sources/B.swift", "old": "x", "new": "y", "expect": "killed"}]}))
        self.w("app/Tests/GuardTests.swift", "final class GuardTests {}")
        self.git("add", "-A")
        self.git("-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "lists")
        base = self.git("rev-parse", "HEAD").stdout.strip()
        self.commit("app/Tests/GuardTests.swift", "final class GuardTests { }")
        self.assertEqual(self.kept(base), [])  # common row: no list
        self.commit("app/Tests/BarTests.swift", "class BarTests { }")
        self.assertEqual(self.kept(base), ["2.json"])  # its own class still keeps it

    def test_slice_by_day(self):
        for n, size in ((8, 1), (43, 1), (85, 100), (127, 1)):  # 43, 85 and 127 % 42 = 1; 8 is not
            self.w(f"scripts/mutants/lists/{n}.json", json.dumps({"entry": n, "filter": "FooTests", "mutants": [
                {"name": f"m{i}", "file": "app/Sources/C.swift", "old": "x", "new": "y", "expect": "killed"}
                for i in range(size)]}))
        self.git("add", "-A")
        self.git("-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "slice")
        base = self.git("rev-parse", "HEAD").stdout.strip()
        self.commit("app/Sources/A.swift", "a2")  # 1.json changed (240 s est); 1 % 42 = 1 too
        names = lambda m: sorted(os.path.basename(p) for j in m["include"] for p in j["lists"].split())
        self.assertEqual(names(run.plan("*.json", 2, self.r, base, 0, 0)), ["1.json"])  # day 0: no list % 42 == 0
        for day in (1, 43, 42 * 9 + 1):  # a day number counts on, the slices come round
            self.assertEqual(names(run.plan("*.json", 2, self.r, base, 0, day)), ["1.json", "127.json", "43.json", "85.json"])
        # 2 jobs x 300 s: 1.json (240) first, 127.json (240) opens job 2, 43.json and 85.json (12120) are deferred.
        self.assertEqual(names(run.plan("*.json", 2, self.r, base, 300, 1)), ["1.json", "127.json"])
        self.assertEqual(names(run.plan("*.json", 1, self.r, base, 300, 1)), ["1.json"])  # one job: the rest of the slice deferred


    def commit_at(self, rel, body, when):
        self.w(rel, body)
        self.git("add", "-A")
        env = dict(os.environ, GIT_COMMITTER_DATE=f"{when} +0000", GIT_AUTHOR_DATE=f"{when} +0000")
        subprocess.run(["git", "-C", self.r, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "c"],
                       env=env, check=True, capture_output=True)

    def add_list(self, n, src, old):
        self.w(f"scripts/mutants/lists/{n}.json", json.dumps({"entry": n, "filter": "NoTests", "mutants": [
            {"name": "m", "file": src, "old": old, "new": "y", "expect": "killed"}]}))

    def test_hunk_must_reach_an_anchor(self):
        lines = [f"l{i}" for i in range(1, 31)]
        self.w("app/Sources/H.swift", "\n".join(lines) + "\n")
        self.add_list(40, "app/Sources/H.swift", "l15\n")
        self.commit_at("README.md", "x", 1700000000)
        base = self.git("rev-parse", "HEAD").stdout.strip()
        self.commit_at("app/Sources/H.swift", "\n".join(["m1"] + lines[1:]) + "\n", 1700000100)
        self.assertEqual(self.kept(base), [])  # line 1, far from line 15: nothing
        self.commit_at("app/Sources/H.swift", "\n".join(["m1"] + lines[1:13] + ["m14"] + lines[14:]) + "\n", 1700000200)
        self.assertEqual(self.kept(base), ["40.json"])  # line 14, next to the anchor
        b2 = self.git("rev-parse", "HEAD").stdout.strip()
        self.commit_at("app/Sources/H.swift", "\n".join(["m1"] + lines[1:13] + ["m14", "gone"] + lines[15:]) + "\n", 1700000300)
        self.assertEqual(run.changed_lists(sorted(glob.glob(os.path.join(self.r, "scripts/mutants/lists/*.json"))),
                                           self.r, b2), {os.path.join(self.r, "scripts/mutants/lists/40.json"): (0, 0)})

    def test_capacity_cap_keeps_the_priority_order(self):
        for n, src in ((50, "Q"), (52, "R"), (53, "S")):
            self.w(f"app/Sources/{src}.swift", "a\nq\nb\n")
            self.add_list(n, f"app/Sources/{src}.swift", "q\n")
        self.add_list(51, "app/Sources/A.swift", "a")
        self.add_list(43, "app/Sources/A.swift", "a")  # 43 % 42 = 1: the slice of day 1
        self.commit_at("README.md", "x", 1700000000)
        base = self.git("rev-parse", "HEAD").stdout.strip()
        self.commit_at("app/Sources/R.swift", "a\nq\nb2\n", 1700000100)  # near the anchor, older
        self.commit_at("app/Sources/S.swift", "a\nq\nb2\n", 1700000200)  # near the anchor, newer
        self.commit_at("app/Sources/Q.swift", "a\nz\nb\n", 1700000300)  # anchor gone
        self.add_list(51, "app/Sources/A.swift", "a ")  # the list JSON changed
        self.commit_at("app/Sources/A.swift", "a", 1700000400)
        order = lambda m: [os.path.basename(p) for j in m["include"] for p in j["lists"].split()]
        # #1886, #2987: broken anchor, the day's slice in file order (1.json, 43.json), changed JSON, then hunks newest first
        self.assertEqual(order(run.plan("*.json", 1, self.r, base, 255 * 6, 1)),
                         ["50.json", "1.json", "43.json", "51.json", "53.json", "52.json"])
        self.assertEqual(order(run.plan("*.json", 1, self.r, base, 255 * 3, 1)), ["50.json", "1.json", "43.json"])

    def test_changed_lists_that_fill_capacity_leave_the_whole_slice_planned(self):
        for n, src in ((52, "R"), (53, "S"), (54, "T")):
            self.w(f"app/Sources/{src}.swift", "a\nq\nb\n")
            self.add_list(n, f"app/Sources/{src}.swift", "q\n")
        self.add_list(43, "app/Sources/Z.swift", "z")  # 43 % 42 = 85 % 42 = 1: the slice of day 1 (with 1.json)
        self.add_list(85, "app/Sources/Z.swift", "z")
        self.commit_at("README.md", "x", 1700000000)
        base = self.git("rev-parse", "HEAD").stdout.strip()
        for i, src in enumerate("RST"):  # three changed lists (rank 3), 240 s each, alone over the capacity
            self.commit_at(f"app/Sources/{src}.swift", "a\nq\nb2\n", 1700000100 + i)
        order = lambda m: [os.path.basename(p) for j in m["include"] for p in j["lists"].split()]
        self.assertEqual(order(run.plan("*.json", 1, self.r, base, 255 * 3, 1)), ["1.json", "43.json", "85.json"])  # all 3 changed lists deferred
        for n, src in ((52, "R"), (53, "S"), (54, "T"), (85, "Z")):  # #2987: nor does a changed list JSON push the slice out
            self.add_list(n, f"app/Sources/{src}.swift", "q" if n < 85 else "zz")
        self.commit_at("README.md", "y", 1700000200)
        self.assertEqual(order(run.plan("*.json", 1, self.r, base, 255 * 3, 1)), ["1.json", "43.json", "85.json"])
        self.assertEqual(order(run.plan("*.json", 1, self.r, base, 255 * 4, 1)), ["1.json", "43.json", "85.json", "52.json"])
        # An unknown rev keeps every list, the day's slice still first.
        self.assertEqual(order(run.plan("*.json", 1, self.r, "none", 255 * 3, 1)), ["1.json", "43.json", "85.json"])


class RealRotation(unittest.TestCase):
    def test_every_real_list_gets_its_turn(self):
        # #2987: with 3 x 15000 s (mutants.yml's nightly) every list of this checkout is planned on its own rotation day, even
        # with nothing changed. Red: the lists have outgrown the rotation: raise run.ROTATION by 7 (a list over 15000 s: split it).
        whole = {os.path.basename(f) for f in glob.glob(os.path.join(run.REPO, "scripts/mutants/lists/*.json"))}
        self.assertGreater(len(whole), 800)
        planned = []
        with unittest.mock.patch.object(run, "changed_lists", lambda *_: {}), \
                contextlib.redirect_stderr(io.StringIO()):
            for day in range(run.ROTATION):
                planned += [os.path.basename(p) for j in run.plan("*.json", 3, run.REPO, "x", 15000, day)["include"]
                            for p in j["lists"].split()]
        self.assertEqual(sorted(whole - set(planned)), [])
        self.assertEqual(len(planned), len(whole))  # once each


class FilterRegex(unittest.TestCase):
    def problems(self, flt):
        with tempfile.TemporaryDirectory() as d:
            os.makedirs(os.path.join(d, "app", "Tests"))
            with open(os.path.join(d, "app", "Tests", "A.swift"), "w") as fh:
                fh.write("final class FooTests {}\n")
            return run.filter_problems(flt, d)

    def test_unbalanced_filter_is_a_problem(self):
        p = self.problems("FooTests|(FooTests|FooTests)|FooTests)")
        self.assertEqual(len([e for e in p if e.startswith("filter is not a valid regex: ")]), 1)

    def test_file_name_removed_row_and_live_extension_row(self):
        with tempfile.TemporaryDirectory() as d:
            os.makedirs(os.path.join(d, "app", "Tests"))
            with open(os.path.join(d, "app", "Tests", "AgentFocusTests.swift"), "w") as fh:
                fh.write("extension FooTests {\n    func testLive() {}\n}\n")
            with open(os.path.join(d, "app", "Tests", "A.swift"), "w") as fh:
                fh.write("final class FooTests {\n    func testOther() {}\n}\n")
            self.assertEqual(run.filter_problems("FooTests/testLive", d), [])  # live extension row
            self.assertEqual(run.filter_problems("AgentFocusTests", d), ["filter class AgentFocusTests not found"])  # file name
            self.assertEqual(run.filter_problems("FooTests/testGone", d), ["filter test FooTests/testGone not found"])  # removed row

    def test_func_must_sit_in_the_named_class_or_its_extension(self):
        with tempfile.TemporaryDirectory() as d:
            os.makedirs(os.path.join(d, "app", "Tests"))
            with open(os.path.join(d, "app", "Tests", "A.swift"), "w") as fh:
                fh.write('final class FooTests {\n    func testOwn() {\n        func testLocal() {}\n    }\n'
                         '    // func testCommented() {}\n    let s = "}{ func testString() {}"\n}\n'
                         '@MainActor final class BarTests {\n    func testBar() {}\n    struct Nested { func testNested() {} }\n}\n')
            with open(os.path.join(d, "app", "Tests", "B.swift"), "w") as fh:
                fh.write("extension FooTests {\n    func testExt() {}\n}\n")
            nf = lambda alt: [f"filter test {alt} not found"]
            self.assertEqual(run.filter_problems("BarTests/testOwn", d), nf("BarTests/testOwn"))  # same file, other class
            self.assertEqual(run.filter_problems("FooTests/testBar", d), nf("FooTests/testBar"))
            self.assertEqual(run.filter_problems("FooTests/testExt", d), [])  # extension in another file
            self.assertEqual(run.filter_problems("BarTests/testBar", d), [])
            self.assertEqual(run.filter_problems("FooTests/testOw", d), [])  # test-name prefix
            self.assertEqual(run.filter_problems("FooTests/(testOwn|testExt)", d), [])
            for gone in ("FooTests/testLocal", "FooTests/testCommented", "FooTests/testString", "BarTests/testNested"):
                self.assertEqual(run.filter_problems(gone, d), nf(gone))  # not direct members
            with open(os.path.join(d, "app", "Tests", "C.swift"), "w") as fh:  # QA r1308: raw strings in the tree
                fh.write('final class RawTests {\n    let a = ##"a"#b"##\n    func testAfterHashes() {}\n'
                         '    let e = #""""#\n    func testAfterEmptyRaw() {}\n'
                         '    let m = """\n    } func testInMulti() {}\n    """\n    func testAfterMulti() {}\n}\n')
            run._TEST_FILES.clear()  # test_files() caches per root; C.swift came after the first read
            for ok in ("RawTests/testAfterHashes", "RawTests/testAfterEmptyRaw", "RawTests/testAfterMulti"):
                self.assertEqual(run.filter_problems(ok, d), [], ok)
            self.assertEqual(run.filter_problems("RawTests/testInMulti", d), nf("RawTests/testInMulti"))

    def test_valid_filter_has_no_problem(self):
        self.assertEqual(self.problems("FooTests|(FooTests)"), [])


class Budget(unittest.TestCase):
    """#1884: a spent --budget starts no baseline; plan sizes the matrix by estimated time."""

    def setUp(self):
        pin_estimates(self)
        self.tmp = tempfile.TemporaryDirectory(dir=os.environ.get("MUT_SCRATCH"))
        self.calls = []
        self.real = run.swift
        run.swift = lambda args, *_: self.calls.append(args) or (0, "Executed 1 test")

    def tearDown(self):
        run.swift = self.real
        self.tmp.cleanup()

    def write_list(self, name, n):
        p = os.path.join(self.tmp.name, "scripts", "mutants", "lists", name)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w") as fh:
            json.dump({"entry": 1, "filter": "FooTests", "mutants": [
                {"name": f"m{i}", "file": "app/A.swift", "old": "x", "new": "y", "expect": "killed"} for i in range(n)]}, fh)
        return p

    def test_spent_budget_runs_no_baseline(self):
        rows = run.run_list(self.write_list("1.json", 3), self.tmp.name, self.tmp.name, 900, False, time.time() - 1)
        self.assertEqual(self.calls, [])
        self.assertEqual([r[3] for r in rows], ["NOT RUN"] * 3)

    def test_plan_shard_count_follows_the_estimate(self):
        for i in range(4):
            self.write_list(f"{i}.json", 6)  # 4 x (120 + 6 x 120) = 3360 s
        self.assertEqual(len(run.plan("*.json", 8, self.tmp.name, None, 1700)["include"]), 2)
        self.assertEqual(len(run.plan("*.json", 8, self.tmp.name, None, 0)["include"]), 4)
        self.assertEqual(run.plan("*.json", 1, self.tmp.name, None, 100), {"include": []})  # all deferred, none planned

    def test_observed_per_mutant_time_overrides_the_default(self):
        # #2767: 1247 took ~210 s a mutant on the 12-20 nightly; at the default 120 s both lists (2 x 1320 s) would fit 2640 s.
        self.write_list("1247.json", 10)
        self.write_list("5.json", 10)
        self.assertEqual(run.plan("*.json", 1, self.tmp.name, None, 2640), {"include": [{"shard": 0, "lists": "scripts/mutants/lists/1247.json"}]})

    def test_the_1123_nightly_shard_defers_what_it_could_not_run(self):
        # #1909: that shard planned these 13 lists (mutants each) into 15000 s at the old 60 + 110 a mutant (#2767: re-sized) and ended with NOT RUN for 1840 (6), 1841, 1846.
        for n, k in ((1544, 15), (1563, 15), (1565, 23), (1757, 9), (1786, 13), (1808, 10), (1809, 15), (1815, 6),
                     (1822, 11), (1834, 12), (1840, 15), (1841, 5), (1846, 11)):
            self.write_list(f"{n}.json", k)
        lists = run.plan("*.json", 1, self.tmp.name, None, 15000)["include"][0]["lists"].split()
        self.assertEqual([os.path.basename(f)[:4] for f in lists],
                         ["1544", "1563", "1565", "1757", "1786", "1808", "1809", "1815", "1841"])  # 1822, 1834, 1840, 1846 deferred (#2767: 1822 fit at 60 + 110 a mutant, not at 120 + 120)

    def test_tail_keeps_the_error_above_the_last_lines(self):
        out = run.tail("a.swift:1:2: error: no\n" + "\n".join(["warning"] * 50), 40)
        self.assertTrue(out.startswith("a.swift:1:2: error: no\n...\n"))
        self.assertEqual(out.count("warning"), 40)


class OwnFilterFirst(unittest.TestCase):
    """A row's own test runs before the whole filter, and red there ends the row."""

    def result(self, own, answers, alone=(0, "Executed 1 test")):
        """The row's result and the filters its test runs used, those of the unmutated tree left out."""
        used = []

        def swift(args, app, *_):
            if args[0] == "build":
                return 0, ""
            flt = args[args.index("--filter") + 1]
            with open(os.path.join(app, "A.swift")) as fh:
                if fh.read() == "x":
                    return (0, "Executed 9 tests") if flt == "ATests" else alone
            used.append(flt)
            return answers[flt]
        with tempfile.TemporaryDirectory() as d, unittest.mock.patch.object(run, "swift", swift), contextlib.redirect_stdout(io.StringIO()):
            os.makedirs(os.path.join(d, "app"))
            with open(os.path.join(d, "app", "A.swift"), "w") as fh:
                fh.write("x")
            m = {"name": "m", "file": "app/A.swift", "old": "x", "new": "y", "expect": "killed"}
            with open(os.path.join(d, "1.json"), "w") as fh:
                json.dump({"entry": 1, "filter": "ATests", "mutants": [dict(m, filter=own) if own else m]}, fh)
            rows = run.run_list(os.path.join(d, "1.json"), d, d, 900, False, time.time() + 900)
        return rows[0][3], used

    def test_it(self):
        red, green, none = (1, "Executed 1 test"), (0, "Executed 1 test"), (1, "Executed 0 tests")
        own = "ATests/testY"
        self.assertEqual(self.result(own, {own: red}), ("KILLED", [own]))
        self.assertEqual(self.result(own, {own: green, "ATests": red}), ("KILLED", [own, "ATests"]))
        self.assertEqual(self.result(own, {own: green, "ATests": green}), ("SURVIVED", [own, "ATests"]))
        self.assertEqual(self.result(own, {own: none, "ATests": green}), ("SURVIVED", [own, "ATests"]))
        self.assertEqual(self.result(own, {own: (None, "")}), ("HANG", [own]))
        self.assertEqual(self.result(None, {"ATests": red}), ("KILLED", ["ATests"]))
        for bad in (red, none, (None, "")):  # not green alone without the fault: it proves nothing about the fault
            self.assertEqual(self.result(own, {own: red, "ATests": green}, alone=bad), ("SURVIVED", ["ATests"]))


class WholeFilter(unittest.TestCase):
    def test_a_rows_own_test_runs(self):
        def whole(flt, *rows):
            return run.whole_filter({"filter": flt, "mutants": [{"filter": r} if r else {} for r in rows]})
        self.assertEqual(whole("ATests|BTests/testX", None, "ATests/testY", "BTests/testX", "ATests"), "ATests|BTests/testX")
        self.assertEqual(whole("ATests", "CTests/testZ|ATests/testY", "CTests/testZ"), "ATests|CTests/testZ")
        self.assertEqual(whole("ATests/testX", "ATests/testY", "DTests"), "ATests/testX|ATests/testY|DTests")
        self.assertEqual(whole("ATests", "CTests/(testA|testB)"), "ATests|CTests/(testA|testB)")


if __name__ == "__main__":
    unittest.main()
