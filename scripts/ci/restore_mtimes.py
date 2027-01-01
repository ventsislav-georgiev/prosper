#!/usr/bin/env python3
"""Source mtimes for an incremental CI debug build (#2245).

actions/checkout writes every file with a fresh mtime, and the Swift driver
skips an input only when its mtime equals the one in its build record, so a
restored build tree recompiled every own file (run 46456458470: 604 s).

  restore  (before the build): every tracked file under app/ gets the mtime it
           had when the cached tree was built (the stamp's per-file record, else
           a fixed old time); files changed between the stamp's commit and HEAD
           get a fresh "now", which no build record holds, and so does every file of
           a module above one whose types hold something else now (#3548, layout.py:
           Swift leaves some of those as they are, with the old layout). No stamp, an
           unreachable commit, another image/SDK/compiler or a Package change keeps
           the checkout's mtimes: a full own-file build, as before.
  stamp    (after the build): records HEAD, what the types of each module hold, and
           every tracked file's mtime that is not the fixed old time into app/.build,
           so it travels with the cache.

Run from the repository root (the Build step passes --root ..):
  python3 -I -B scripts/ci/restore_mtimes.py restore|stamp
"""

import argparse
import json
import os
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))   # -I leaves it out
import layout  # noqa: E402

OLD_NS = 946684800 * 10**9  # 2000-01-01T00:00:00Z, the mtime of every file unchanged since the stamp
FULL_BUILD = ("Package.swift", "Package.resolved")


def git(root, *args, check=True):
    p = subprocess.run(["git", "-C", root, *args], capture_output=True)
    if check and p.returncode != 0:
        raise RuntimeError(f"git {' '.join(args)}: {p.stderr.decode(errors='replace').strip()}")
    return p


def tracked(root, sub):
    out = git(root, "ls-files", "-z", "--", sub).stdout.decode()
    return [f for f in out.split("\0") if f]


def stamp_path(root, sub):
    return os.path.join(root, sub, ".build", "ci-source-stamp.json")


def toolchain():
    """The runner image, SDK build and compiler the tree is built with. A stamp from another one means a full
    build: the any-image restore-key can hand over a tree built against another SDK (QA v1001)."""
    def out(*cmd):
        try:
            return subprocess.run(cmd, capture_output=True, text=True, timeout=60).stdout.strip()
        except (OSError, subprocess.SubprocessError):
            return ""
    return {"image": os.environ.get("ImageVersion", ""),
            "sdk": out("xcrun", "--sdk", "macosx", "--show-sdk-build-version"),
            "swift": out("swift", "--version")}


def has_commit(root, sha):
    return git(root, "cat-file", "-e", f"{sha}^{{commit}}", check=False).returncode == 0


def plan(root, sub, log=print):
    """Returns {path: mtime_ns} to apply, or None for a full build (mtimes untouched)."""
    try:
        with open(stamp_path(root, sub)) as f:
            st = json.load(f)
        sha, prior, holds = st["commit"], st.get("mtimes", {}), st["holds"]
        if not isinstance(sha, str) or not isinstance(prior, dict) or not isinstance(holds, dict):
            raise ValueError("bad stamp")
    except (OSError, ValueError, KeyError, TypeError) as e:
        log(f"restore_mtimes: full build: no usable stamp ({e})")
        return None
    if st.get("toolchain") != toolchain():
        log(f"restore_mtimes: full build: the tree was built by another image, SDK or compiler ({st.get('toolchain')})")
        return None
    if not has_commit(root, sha):
        # Shallow checkout: fetch just the stamped commit; on failure build in full.
        git(root, "fetch", "--quiet", "--no-tags", "--depth=1", "origin", sha, check=False)
        if not has_commit(root, sha):
            log(f"restore_mtimes: full build: stamped commit {sha} unreachable")
            return None
    d = git(root, "diff", "--name-only", "--no-renames", "-z", sha, "HEAD", "--", sub, check=False)
    if d.returncode != 0:
        log(f"restore_mtimes: full build: git diff {sha} HEAD failed")
        return None
    changed = {f for f in d.stdout.decode().split("\0") if f}
    pkg = sorted(f for f in changed if f in (f"{sub}/{n}" for n in FULL_BUILD))
    if pkg:
        log(f"restore_mtimes: full build: {', '.join(pkg)} changed since {sha}")
        return None
    above, modules, _ = layout.above(os.path.join(root, sub), holds)
    above = {os.path.relpath(p, root) for p in above}
    if modules:
        log(f"restore_mtimes: {', '.join(modules)} changed what their types hold: {len(above - changed)} more files above them are new")
    now = time.time_ns()  # newer than, and unequal to, every recorded mtime
    out = {}
    for f in tracked(root, sub):
        if f in changed or f in above:
            out[f] = now
        else:
            v = prior.get(f, OLD_NS)
            out[f] = v if isinstance(v, int) and v > 0 else now
    n = sum(1 for v in out.values() if v == now)
    log(f"restore_mtimes: incremental from {sha}: {n} new, {len(out) - n} unchanged")
    return out


def restore(root, sub, log=print):
    p = plan(root, sub, log)
    for f, ns in (p or {}).items():
        path = os.path.join(root, f)
        if os.path.lexists(path) and not os.path.islink(path):
            os.utime(path, ns=(ns, ns))
    return p


def stamp(root, sub):
    head = git(root, "rev-parse", "HEAD").stdout.decode().strip()
    mt = {}
    for f in tracked(root, sub):
        try:
            ns = os.lstat(os.path.join(root, f)).st_mtime_ns
        except OSError:
            continue
        if ns != OLD_NS:
            mt[f] = ns
    path = stamp_path(root, sub)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path + ".tmp", "w") as f:
        json.dump({"commit": head, "mtimes": mt, "toolchain": toolchain(), "holds": layout.look(os.path.join(root, sub))[1]}, f, sort_keys=True)
    os.replace(path + ".tmp", path)
    print(f"restore_mtimes: stamped {head} ({len(mt)} recorded mtimes)")


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("cmd", choices=("restore", "stamp"))
    ap.add_argument("--root", default=".", help="repository root")
    ap.add_argument("--sub", default="app", help="package directory, relative to the root")
    a = ap.parse_args(argv)
    if a.cmd == "restore":
        try:
            restore(a.root, a.sub)
        except (OSError, RuntimeError) as e:
            # Every mtime already applied is right on its own (unchanged since the stamp);
            # the rest keep the checkout's fresh mtime, so the build is only slower.
            print(f"restore_mtimes: stopped, the rest builds in full: {e}")
    else:
        stamp(a.root, a.sub)
    return 0


if __name__ == "__main__":
    sys.exit(main())
