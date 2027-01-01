#!/usr/bin/env python3
"""Self-test for restore_mtimes.py (#2245): python3 -I -B scripts/ci/restore_mtimes_test.py

Builds throwaway git repos (a bare "origin" plus a shallow clone, as actions/checkout
makes) under $RESTORE_MTIMES_SCRATCH or the system temp dir.
"""

import json
import os
import subprocess
import sys
import tempfile
import time
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import restore_mtimes as rm  # noqa: E402

ENV = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.invalid",
       "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.invalid",
       "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}


def run(*args, cwd):
    subprocess.run(args, cwd=cwd, env=ENV, check=True, capture_output=True)


def write(root, rel, text):
    p = os.path.join(root, rel)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "w") as f:
        f.write(text)


def commit(root, msg):
    run("git", "add", "-A", cwd=root)
    run("git", "commit", "-q", "-m", msg, cwd=root)
    return subprocess.run(["git", "rev-parse", "HEAD"], cwd=root, env=ENV, check=True,
                          capture_output=True, text=True).stdout.strip()


class RestoreMtimesTests(unittest.TestCase):
    def setUp(self):
        base = os.environ.get("RESTORE_MTIMES_SCRATCH") or None
        if base:
            os.makedirs(base, exist_ok=True)
        self._tmp = tempfile.TemporaryDirectory(dir=base)
        self.dir = self._tmp.name
        self.up = os.path.join(self.dir, "up")
        os.makedirs(self.up)
        run("git", "init", "-q", "-b", "main", cwd=self.up)
        write(self.up, "app/Package.swift", "// pkg\n")
        write(self.up, "app/Package.resolved", "{}\n")
        write(self.up, "app/Sources/A/a.swift", "let a = 1\n")
        write(self.up, "app/Sources/A/b.swift", "let b = 1\n")
        write(self.up, "app/Tests/T/t.swift", "let t = 1\n")
        write(self.up, "docs/readme.md", "outside app\n")
        self.c1 = commit(self.up, "one")
        self.log = []

    def tearDown(self):
        self._tmp.cleanup()

    def clone(self, name="ci"):
        # Shallow, single commit, like actions/checkout (fetch-depth 1).
        dst = os.path.join(self.dir, name)
        run("git", "clone", "-q", "--depth=1", "--no-local", "file://" + self.up, dst, cwd=self.dir)
        return dst

    def mtime(self, root, rel):
        return os.stat(os.path.join(root, rel)).st_mtime_ns

    def restore(self, root):
        return rm.restore(root, "app", log=self.log.append)

    def build_at_c1(self):
        """A CI run at c1: checkout, full build (no stamp), stamp. Returns the tree's .build."""
        ci = self.clone("built")
        self.assertIsNone(self.restore(ci))
        rm.stamp(ci, "app")
        return ci

    def carry_build_tree(self, src, dst):
        os.makedirs(os.path.join(dst, "app", ".build"), exist_ok=True)
        with open(rm.stamp_path(src, "app")) as f, open(rm.stamp_path(dst, "app"), "w") as g:
            g.write(f.read())

    def test_unchanged_keep_recorded_mtime_changed_get_new(self):
        built = self.build_at_c1()
        recorded = {f: self.mtime(built, f) for f in ("app/Sources/A/a.swift", "app/Sources/A/b.swift", "app/Tests/T/t.swift")}
        write(self.up, "app/Sources/A/a.swift", "let a = 2\n")
        write(self.up, "app/Sources/A/c.swift", "let c = 1\n")
        commit(self.up, "two")
        time.sleep(0.01)
        ci = self.clone()  # shallow: c1 not present until fetched
        self.carry_build_tree(built, ci)
        before = time.time_ns()
        self.assertIsNotNone(self.restore(ci))
        # Unchanged: exactly the mtime the build record saw.
        self.assertEqual(self.mtime(ci, "app/Sources/A/b.swift"), recorded["app/Sources/A/b.swift"])
        self.assertEqual(self.mtime(ci, "app/Tests/T/t.swift"), recorded["app/Tests/T/t.swift"])
        # Changed and added: new, unequal to anything recorded.
        for f in ("app/Sources/A/a.swift", "app/Sources/A/c.swift"):
            self.assertGreaterEqual(self.mtime(ci, f), before)
            self.assertNotIn(self.mtime(ci, f), recorded.values())
        # Outside app/ untouched.
        self.assertGreaterEqual(self.mtime(ci, "docs/readme.md"), self.mtime(ci, "app/Sources/A/b.swift"))

    def test_unrecorded_unchanged_file_gets_fixed_old_time(self):
        built = self.build_at_c1()
        # A stamp without a file's entry means the build saw the fixed old time.
        with open(rm.stamp_path(built, "app"), "w") as f:
            json.dump({"commit": self.c1, "mtimes": {}, "toolchain": rm.toolchain(), "holds": rm.layout.look(os.path.join(built, "app"))[1]}, f)
        write(self.up, "app/Tests/T/t.swift", "let t = 2\n")
        commit(self.up, "two")
        ci = self.clone()
        self.carry_build_tree(built, ci)
        self.restore(ci)
        self.assertEqual(self.mtime(ci, "app/Sources/A/a.swift"), rm.OLD_NS)
        self.assertGreater(self.mtime(ci, "app/Tests/T/t.swift"), rm.OLD_NS)

    def test_carried_mtime_survives_a_second_run(self):
        # Run 2 changes a.swift (fresh mtime, recorded); run 3 changes only t.swift:
        # a.swift must come back with run 2's mtime, not the fixed old one.
        built = self.build_at_c1()
        write(self.up, "app/Sources/A/a.swift", "let a = 2\n")
        commit(self.up, "two")
        run2 = self.clone("run2")
        self.carry_build_tree(built, run2)
        self.restore(run2)
        a2 = self.mtime(run2, "app/Sources/A/a.swift")
        rm.stamp(run2, "app")
        write(self.up, "app/Tests/T/t.swift", "let t = 2\n")
        commit(self.up, "three")
        run3 = self.clone("run3")
        self.carry_build_tree(run2, run3)
        self.restore(run3)
        self.assertEqual(self.mtime(run3, "app/Sources/A/a.swift"), a2)
        self.assertGreater(self.mtime(run3, "app/Tests/T/t.swift"), a2)

    def test_modules_above_a_changed_layout_are_new(self):
        # #3548: D holds C's type by way of B's and names neither C nor its file: its object kept the old layout.
        write(self.up, "app/Sources/C/c.swift", "public struct Inner {\n    public var x: Int\n    func f() { print(1) }\n}\n")
        write(self.up, "app/Sources/B/b.swift", "import C\npublic struct Outer { public var inner: Inner }\n")
        write(self.up, "app/Sources/D/d.swift", "@testable import B\nfunc use(_ o: Outer) {}\n")
        commit(self.up, "three modules")
        above = ("app/Sources/B/b.swift", "app/Sources/D/d.swift")
        for what, text, is_new in (("body", "public struct Inner {\n    public var x: Int\n    func f() { print(2) }\n}\n", False),
                                   ("member", "public struct Inner {\n    public var x: Int\n    public var y: Int\n    func f() { print(2) }\n}\n", True)):
            with self.subTest(what=what):
                built = self.clone("built-" + what)
                rm.stamp(built, "app")
                old = {f: self.mtime(built, f) for f in above + ("app/Sources/A/a.swift",)}
                write(self.up, "app/Sources/C/c.swift", text)
                commit(self.up, what)
                time.sleep(0.01)
                ci = self.clone("ci-" + what)
                self.carry_build_tree(built, ci)
                self.assertIsNotNone(self.restore(ci))
                for f in above:
                    self.assertEqual(self.mtime(ci, f) > old[f], is_new, f)
                self.assertEqual(self.mtime(ci, "app/Sources/A/a.swift"), old["app/Sources/A/a.swift"], "not above it")

    def test_stamp_without_what_the_types_hold_leaves_all_new(self):
        built = self.build_at_c1()
        with open(rm.stamp_path(built, "app")) as f:
            st = json.load(f)
        del st["holds"]
        with open(rm.stamp_path(built, "app"), "w") as f:
            json.dump(st, f)
        ci = self.clone()
        self.carry_build_tree(built, ci)
        self.assertIsNone(self.restore(ci))
        self.assertIn("no usable stamp", self.log[-1])

    def test_missing_stamp_leaves_all_new(self):
        ci = self.clone()
        before = {f: self.mtime(ci, f) for f in ("app/Sources/A/a.swift", "app/Tests/T/t.swift")}
        self.assertIsNone(self.restore(ci))
        self.assertIn("no usable stamp", self.log[-1])
        for f, ns in before.items():
            self.assertEqual(self.mtime(ci, f), ns)
            self.assertGreater(ns, rm.OLD_NS)

    def test_corrupt_stamp_leaves_all_new(self):
        ci = self.clone()
        os.makedirs(os.path.join(ci, "app", ".build"))
        with open(rm.stamp_path(ci, "app"), "w") as f:
            f.write("{not json")
        self.assertIsNone(self.restore(ci))
        self.assertGreater(self.mtime(ci, "app/Sources/A/a.swift"), rm.OLD_NS)

    def test_unreachable_sha_leaves_all_new(self):
        ci = self.clone()
        os.makedirs(os.path.join(ci, "app", ".build"))
        with open(rm.stamp_path(ci, "app"), "w") as f:
            json.dump({"commit": "0123456789abcdef" * 2 + "01234567", "mtimes": {}, "toolchain": rm.toolchain(), "holds": {}}, f)
        before = self.mtime(ci, "app/Sources/A/a.swift")
        self.assertIsNone(self.restore(ci))
        self.assertIn("unreachable", self.log[-1])
        self.assertEqual(self.mtime(ci, "app/Sources/A/a.swift"), before)

    def test_package_change_leaves_all_new(self):
        for name in ("Package.swift", "Package.resolved"):
            with self.subTest(name=name):
                built = self.clone(f"built-{name}")
                rm.stamp(built, "app")
                write(self.up, f"app/{name}", f"// {name} changed\n")
                commit(self.up, f"pkg {name}")
                ci = self.clone(f"ci-{name}")
                self.carry_build_tree(built, ci)
                before = self.mtime(ci, "app/Sources/A/b.swift")
                self.assertIsNone(self.restore(ci))
                self.assertIn(f"app/{name} changed since", self.log[-1])
                self.assertEqual(self.mtime(ci, "app/Sources/A/b.swift"), before)

    def test_other_toolchain_leaves_all_new(self):
        built = self.clone("built-tc")
        rm.stamp(built, "app")
        ci = self.clone("ci-tc")
        self.carry_build_tree(built, ci)
        before = self.mtime(ci, "app/Sources/A/b.swift")
        orig = rm.toolchain
        try:
            rm.toolchain = lambda: dict(orig(), image="another-image")
            self.assertIsNone(self.restore(ci))
        finally:
            rm.toolchain = orig
        self.assertIn("another image, SDK or compiler", self.log[-1])
        self.assertEqual(self.mtime(ci, "app/Sources/A/b.swift"), before)
        self.assertIsNotNone(self.restore(ci), "the same toolchain restores")

    def test_stamp_records_head_and_skips_old(self):
        ci = self.clone()
        os.utime(os.path.join(ci, "app/Sources/A/b.swift"), ns=(rm.OLD_NS, rm.OLD_NS))
        rm.stamp(ci, "app")
        with open(rm.stamp_path(ci, "app")) as f:
            st = json.load(f)
        self.assertEqual(st["commit"], self.c1)
        self.assertNotIn("app/Sources/A/b.swift", st["mtimes"])
        self.assertIn("app/Sources/A/a.swift", st["mtimes"])
        self.assertNotIn("docs/readme.md", st["mtimes"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
