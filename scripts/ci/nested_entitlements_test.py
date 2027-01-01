#!/usr/bin/env python3
"""Self-test for nested-entitlements.sh (#3047): python3 -I -B scripts/ci/nested_entitlements_test.py

Builds a made-up Prosper.app from one tiny C program in the system temp dir and signs it ad hoc (no keychain, no
certificate, no timestamp). Nothing in it is ever started. macOS only: it needs cc and codesign.
"""

import os
import plistlib
import re
import shutil
import subprocess
import tempfile
import unittest

SCRIPTS = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(SCRIPTS, "nested-entitlements.sh")
AUDIO = "com.apple.security.device.audio-input"
CALENDARS = "com.apple.security.personal-information.calendars"
EVENTS = "com.apple.security.automation.apple-events"
JIT = "com.apple.security.cs.allow-jit"
DEBUGGER = "com.apple.security.cs.debugger"
FOUR = {JIT, EVENTS, CALENDARS, AUDIO}
SPARKLE = "Contents/Frameworks/Sparkle.framework"
LLAMA = "Contents/Frameworks/llama.framework"
HELPER = "Contents/MacOS/ProsperHelper"
PROCESS_HELPER = "Contents/MacOS/ProsperProcessHelper"
MEMORY_TOOL = "Contents/MacOS/ProsperMemoryTool"
PRACTICE = "Contents/MacOS/ProcessLabPractice"
BROKER = "Contents/MacOS/ProsperExtensionBroker"
MAIN = "Contents/MacOS/ProsperApp"
GROUP = "keychain-access-groups"
LABEL = "eu.illegible.prosper.processhelper"
JOB = f"Contents/Library/LaunchDaemons/{LABEL}.plist"
AUTOUPDATE = SPARKLE + "/Versions/B/Autoupdate"
UPDATER = SPARKLE + "/Versions/B/Updater.app"
XPC = SPARKLE + "/Versions/B/XPCServices"

# What each program must end up with, written out here a second time on purpose: a change of the table is a decision.
WANT = {
    HELPER: set(),
    PROCESS_HELPER: set(),
    "Contents/MacOS/CCPoolKeeper": set(),
    "Contents/MacOS/ProsperAppStage": set(),
    MEMORY_TOOL: {DEBUGGER},
    PRACTICE: set(),
    BROKER: set(),
    "Contents/Resources/dch": set(),
    "Contents/Helpers/bun": {JIT},
    "Contents/Helpers/codex": {JIT},
    AUTOUPDATE: set(),
    UPDATER + "/Contents/MacOS/Updater": set(),
    XPC + "/Downloader.xpc/Contents/MacOS/Downloader": set(),
    XPC + "/Installer.xpc/Contents/MacOS/Installer": set(),
    SPARKLE + "/Versions/B/Sparkle": set(),
    LLAMA + "/Versions/A/llama": set(),
}


def run(*args):
    return subprocess.run(args, capture_output=True, text=True)


def codesign(*args):
    r = run("/usr/bin/codesign", *args)
    if r.returncode:
        raise AssertionError(f"codesign {args}: {r.stderr}")
    return r


def info(path, name, identifier, kind):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        plistlib.dump({"CFBundleExecutable": name, "CFBundleIdentifier": identifier, "CFBundlePackageType": kind,
                       "CFBundleName": name, "CFBundleVersion": "1"}, f)


class NestedEntitlementsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._tmp = tempfile.TemporaryDirectory()
        cls.root = cls._tmp.name
        src = os.path.join(cls.root, "t.c")
        with open(src, "w") as f:
            f.write("int main(void) { return 0; }\nint lib(void) { return 1; }\n")
        cls.exe, cls.lib = os.path.join(cls.root, "exe"), os.path.join(cls.root, "lib")
        for args in ([src, "-o", cls.exe], ["-dynamiclib", src, "-o", cls.lib]):
            subprocess.run(["/usr/bin/cc", *args], check=True, capture_output=True)
        cls.ent = os.path.join(cls.root, "four.plist")
        with open(cls.ent, "wb") as f:
            plistlib.dump({k: True for k in FOUR}, f)
        # As bundle.sh leaves the app after its --deep pass: every nested program carries the four.
        cls.deep = os.path.join(cls.root, "deep", "Prosper.app")
        cls.build(cls.deep)
        codesign("--force", "--sign", "-", os.path.join(cls.deep, "Contents/Resources/dch"))
        codesign("--force", "--sign", "-", "--identifier", "eu.illegible.prosper.extensions",
                 os.path.join(cls.deep, BROKER))
        codesign("--force", "--sign", "-", "--options", "runtime", "--deep", "--preserve-metadata=identifier",
                 "--entitlements", cls.ent, cls.deep)

    @classmethod
    def tearDownClass(cls):
        cls._tmp.cleanup()

    @classmethod
    def build(cls, app):
        info(app + "/Contents/Info.plist", "ProsperApp", "eu.illegible.prosper", "APPL")
        for rel in ["Contents/MacOS/ProsperApp", *WANT]:
            os.makedirs(os.path.dirname(os.path.join(app, rel)), exist_ok=True)
            library = rel.endswith(("/Sparkle", "/llama"))
            shutil.copy(cls.lib if library else cls.exe, os.path.join(app, rel))
        with open(app + "/Contents/Helpers/plugin-host.js", "w") as f:
            f.write("// not a program\n")
        for bundle, name, kind in [(UPDATER, "Updater", "APPL"), (XPC + "/Downloader.xpc", "Downloader", "XPC!"),
                                   (XPC + "/Installer.xpc", "Installer", "XPC!")]:
            info(f"{app}/{bundle}/Contents/Info.plist", name, "org.example." + name, kind)
        for fw, version, name, links in [(SPARKLE, "B", "Sparkle", ["Autoupdate", "Updater.app", "XPCServices"]),
                                         (LLAMA, "A", "llama", [])]:
            info(f"{app}/{fw}/Versions/{version}/Resources/Info.plist", name, "org.example." + name, "FMWK")
            os.symlink(version, f"{app}/{fw}/Versions/Current")
            for link in [name, "Resources", *links]:
                os.symlink("Versions/Current/" + link, f"{app}/{fw}/{link}")

    def setUp(self):
        self.app = os.path.join(self.root, self._testMethodName, "Prosper.app")
        # ditto keeps extended attributes: the signature of plugin-host.js, a script, lies in them.
        subprocess.run(["/usr/bin/ditto", self.deep, self.app], check=True)

    def tearDown(self):
        shutil.rmtree(os.path.dirname(self.app))

    def path(self, rel):
        return os.path.join(self.app, rel)

    def rights(self, rel):
        out = subprocess.run(["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", self.path(rel)],
                             capture_output=True, check=True).stdout
        return set(plistlib.loads(out)) if out else set()

    def described(self, rel):
        return codesign("-dv", self.path(rel)).stderr

    def seal(self):
        codesign("--force", "--sign", "-", "--options", "runtime", "--entitlements", self.ent, self.app)

    def sign(self):
        """What bundle.sh does after its --deep pass."""
        r = run("/bin/bash", SCRIPT, "sign", self.app, "--force", "--sign", "-", "--options", "runtime")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.seal()

    def check(self, mode="check"):
        return run("/bin/bash", SCRIPT, mode, self.app)

    def resign(self, rel, keys, *flags):
        plist = os.path.join(os.path.dirname(self.app), "e.plist")
        with open(plist, "wb") as f:
            plistlib.dump(keys, f)
        codesign("--force", "--sign", "-", *flags, "--entitlements", plist, self.path(rel))

    def test_the_deep_pass_alone_gives_the_four_and_fails_the_check(self):
        self.assertEqual(self.rights(HELPER), FOUR)
        self.assertEqual(self.rights(AUTOUPDATE), FOUR)
        # dch lies in Resources, where --deep does not go: it never had them.
        self.assertEqual(self.rights("Contents/Resources/dch"), set())
        r = self.check()
        self.assertEqual(r.returncode, 1)
        self.assertIn(f"error: {HELPER} carries entitlements [", r.stderr)

    def test_after_the_pass_each_program_has_its_own_and_the_app_verifies(self):
        self.sign()
        self.assertEqual({rel: self.rights(rel) for rel in WANT}, WANT)
        self.assertEqual(self.rights("Contents/MacOS/ProsperApp"), FOUR)
        codesign("--verify", "--deep", "--strict", self.app)
        r = self.check()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn(f"{len(WANT)} nested programs", r.stdout)

    def test_the_pass_keeps_identifiers_and_the_hardened_runtime(self):
        before = {rel: re.search(r"^Identifier=(.*)$", self.described(rel), re.M).group(1) for rel in WANT}
        self.assertEqual(before[BROKER], "eu.illegible.prosper.extensions")
        self.sign()
        for rel, identifier in before.items():
            text = self.described(rel)
            self.assertIn(f"Identifier={identifier}\n", text, rel)
            self.assertRegex(text, r"flags=\S*runtime", rel)

    def test_a_missing_optional_program_is_no_error(self):
        for name in ["bun", "codex"]:
            os.remove(self.path("Contents/Helpers/" + name))
        self.sign()
        self.assertEqual(self.check().returncode, 0)

    def test_the_process_helper_may_be_missing_and_has_no_right_when_there(self):
        self.sign()
        self.resign(PROCESS_HELPER, {"com.apple.security.cs.debugger": True})
        self.seal()
        self.assertRed(f"error: {PROCESS_HELPER} carries entitlements [com.apple.security.cs.debugger], the table says [].")
        os.remove(self.path(PROCESS_HELPER))
        self.sign()
        r = self.check()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn(f"{len(WANT) - 1} nested programs", r.stdout)

    def test_bundle_sh_takes_the_process_helper_only_when_asked(self):
        """Its own block of bundle.sh, run on an empty app: without the variable, with another value, with 1."""
        with open(os.path.join(SCRIPTS, "bundle.sh"), encoding="utf-8") as f:
            text = f.read()
        block = text[text.index("# #3200:"):text.index("# #1676:")]
        check = text[text.index("  # #3322: after the last"):text.index('  echo "Signed for notarization.')]
        self.assertEqual(text.count("ProsperProcessHelper"), (block + check).count("ProsperProcessHelper"))
        root = os.path.dirname(self.app)
        app, built = os.path.join(root, "new", "Prosper.app"), os.path.join(root, "app/.build/release/ProsperProcessHelper")
        os.makedirs(app + "/Contents/MacOS")
        head = "set -euo pipefail\nROOT=$1; APP=$2; PROFILE=release; SIGN_FLAGS=(--force --sign - --options runtime)\n"

        def bundle(value):
            env = {"PATH": "/usr/bin:/bin", **({} if value is None else {"PROSPER_PROCESS_HELPER": value})}
            return subprocess.run(["/bin/bash", "-c", head + block, "-", root, app], env=env, capture_output=True, text=True)

        self.assertEqual(bundle("1").returncode, 1, "asked for and not built")
        os.makedirs(os.path.dirname(built))
        shutil.copy(self.exe, built)
        for value in [None, "", "0"]:
            self.assertEqual(bundle(value).returncode, 0)
            self.assertEqual(os.listdir(app + "/Contents/MacOS"), [])
            self.assertFalse(os.path.exists(app + "/Contents/Library"))
        r = bundle("1")
        self.assertEqual((r.returncode, r.stderr), (0, ""))
        self.assertIn("runtime", codesign("-dv", app + "/Contents/MacOS/ProsperProcessHelper").stderr)
        with open(f"{app}/{JOB}", "rb") as f:
            self.assertEqual(plistlib.load(f), {
                "Label": LABEL, "BundleProgram": PROCESS_HELPER, "MachServices": {LABEL: True},
                "AssociatedBundleIdentifiers": ["eu.illegible.prosper"]})
        # #3322: a signature that fails (here: rights from a file that is not there) stops the build and says why.
        head = head.replace("runtime)", "runtime --entitlements /nonexistent/e.plist)")
        r = bundle("1")
        self.assertEqual(r.returncode, 1)
        self.assertIn("error: codesign ProsperProcessHelper failed.", r.stderr)
        self.assertIn("  codesign(helper): ", r.stderr)
        self.assertEqual(bundle(None).returncode, 0)

    def test_bundle_sh_checks_the_process_helper_after_the_last_signature(self):
        """#3322: only for a Developer ID. The part itself runs on the made-up helper, which has no certificate."""
        with open(os.path.join(SCRIPTS, "bundle.sh"), encoding="utf-8") as f:
            text = f.read()
        notarized, plain = text[text.index('if [[ "$NOTARIZE" == 1 ]]; then\n  # --- Developer ID'):].split("\nelse\n  # --- Self-signed", 1)
        self.assertEqual(text.count('-R="$PROCESS_HELPER_RULE"'), 1)
        part = notarized[notarized.index("  # #3322: after the last"):notarized.index('  check_memory_tool release')]
        self.assertIn('-R="$PROCESS_HELPER_RULE"', part)
        signs = [m.start() for m in re.finditer(r'(?:codesign|" sign "\$APP") "\$\{SIGN_FLAGS', notarized)]
        self.assertEqual(len(signs), 4)
        self.assertLess(max(signs), notarized.index(part))
        self.assertNotIn("PROCESS_HELPER", plain)
        rule = re.search(r"^  PROCESS_HELPER_RULE='(.*)'$", text, re.M).group(1)
        self.assertTrue(rule.startswith(f'identifier "{LABEL}" and '))

        def checked(rule, value="1"):
            env = {"PATH": "/usr/bin:/bin", "PROSPER_PROCESS_HELPER": value}
            return subprocess.run(["/bin/bash", "-c", "set -euo pipefail\nAPP=$1; PROCESS_HELPER_RULE=$2\n" + part, "-", self.app, rule],
                                  env=env, capture_output=True, text=True)

        self.name_helper()
        r = checked(rule)
        self.assertEqual(r.returncode, 1, "no certificate")
        self.assertIn("failed to satisfy", r.stderr)
        self.assertIn("error: ProsperProcessHelper does not meet the rule", r.stderr)
        self.assertEqual(checked(rule, "").returncode, 0, "a build without the helper")
        r = checked(f'identifier "{LABEL}"')
        self.assertEqual((r.returncode, r.stderr), (0, ""), "a rule that it meets")
        self.assertEqual(checked('identifier "eu.illegible.prosper"').returncode, 1)
        os.remove(self.path(PROCESS_HELPER))
        self.assertEqual(checked(f'identifier "{LABEL}"').returncode, 1, "it is not there")

    def name_helper(self, identifier=None, *flags):
        codesign("--force", "--sign", "-", "--identifier", identifier or LABEL, *(flags or ("--options", "runtime")), self.path(PROCESS_HELPER))

    def test_the_preflight_of_a_release_looks_at_the_process_helper(self):
        """#3322: the part of release.yml itself, as its shell runs it."""
        with open(os.path.join(os.path.dirname(SCRIPTS), ".github/workflows/release.yml"), encoding="utf-8") as f:
            text = f.read()
        bundling = text[text.index("- name: Bundle Prosper.app\n"):text.index("- name: Notarize + staple\n")]
        self.assertIn('\n          PROSPER_PROCESS_HELPER: "1"\n        run: |\n          ./scripts/bundle.sh release\n', bundling)
        self.assertEqual(text.count("scripts/bundle.sh release"), 1)
        part = text[text.index("          # #3322: the root helper of Process Inspector"):text.index("          # #3557: the practice program")]
        self.assertGreater(text.index(part), text.index("- name: Notarize + staple\n"))
        job = self.path(JOB)

        def put_job(label):
            os.makedirs(os.path.dirname(job), exist_ok=True)
            with open(job, "wb") as f:
                plistlib.dump({"Label": label}, f)

        def preflight(red=None):
            r = subprocess.run(["/bin/bash", "-e", "-c", "APP=$1\n" + part + "echo passed\n", "-", self.app], capture_output=True, text=True)
            if red is None:
                self.assertEqual((r.returncode, r.stdout), (0, "passed\n"), r.stderr)
            else:
                self.assertEqual(r.returncode, 1, r.stdout)
                self.assertTrue(r.stdout.startswith("::error::"), r.stdout)
                self.assertIn(red, r.stdout)

        put_job(LABEL)
        self.name_helper()
        preflight()
        self.name_helper("ProsperProcessHelper")
        preflight(f"not signed as {LABEL}: Identifier=ProsperProcessHelper")
        self.name_helper(LABEL + ".other")
        preflight("not signed as")
        self.name_helper(LABEL, "--options", "library")
        preflight("lacks the Hardened Runtime")
        self.resign(PROCESS_HELPER, {JIT: True}, "--options", "runtime", "--identifier", LABEL)
        preflight("carries entitlements")
        self.name_helper()
        put_job("eu.illegible.prosper.other")
        preflight("its label is not")
        os.remove(job)
        preflight(f"{LABEL}.plist is missing")
        put_job(LABEL)
        os.remove(self.path(PROCESS_HELPER))
        preflight("ProsperProcessHelper is missing")

    def test_a_signature_that_fails_stops_the_pass(self):
        r = run("/bin/bash", SCRIPT, "sign", self.app, "--force", "--sign", "No Such Identity 3047")
        self.assertNotEqual(r.returncode, 0)

    def assertRed(self, *parts, mode="check"):
        r = self.check(mode)
        self.assertEqual(r.returncode, 1, r.stdout)
        for part in parts:
            self.assertIn(part, r.stderr)

    def test_an_extra_right_is_red(self):
        self.sign()
        self.resign(HELPER, {JIT: True})
        self.seal()
        self.assertRed(f"error: {HELPER} carries entitlements [{JIT}], the table says [].")

    def test_a_keychain_group_on_the_updater_is_red(self):
        self.sign()
        self.resign(AUTOUPDATE, {"keychain-access-groups": ["TEAM.example"]})
        codesign("--force", "--sign", "-", self.path(SPARKLE))
        self.seal()
        self.assertRed(f"error: {AUTOUPDATE} carries entitlements [keychain-access-groups=<array>]")

    def test_a_missing_right_is_red(self):
        self.sign()
        self.resign("Contents/Helpers/bun", {})
        self.seal()
        self.assertRed(f"error: Contents/Helpers/bun carries entitlements [], the table says [{JIT}].")

    def test_a_right_set_to_false_is_red(self):
        self.sign()
        self.resign("Contents/Helpers/bun", {JIT: False})
        self.seal()
        self.assertRed(f"{JIT}=<false/>")

    def with_word(self, rel, word):
        """The tiny program with a word in it, in the place of `rel`, signed as the pass left it."""
        src, exe = os.path.join(os.path.dirname(self.app), "w.c"), self.path(rel)
        with open(src, "w") as f:
            f.write(f'const char *word = "{word}";\nint main(void) {{ return word[0] == 0; }}\n')
        subprocess.run(["/usr/bin/cc", src, "-o", exe], check=True, capture_output=True)
        codesign("--force", "--sign", "-", exe)
        self.seal()

    def test_a_debug_word_in_the_display_helper_is_red_for_a_release_only(self):
        stage = "Contents/MacOS/ProsperAppStage"
        for word in ["--any-parent", "--make-a-real-display"]:
            self.sign()
            self.with_word(stage, word)
            self.assertRed(f"{stage} contains {word}: a debug build of it must not ship.")
        self.with_word(stage, "--any-other")
        self.assertEqual(self.check().returncode, 0)
        self.with_word("Contents/MacOS/CCPoolKeeper", "--any-parent")
        self.assertEqual(self.check().returncode, 0, "only the helper's own words count")
        self.with_word(stage, "--any-parent")
        codesign("--force", "--deep", "--preserve-metadata=identifier", "--sign", "-", self.app)
        r = self.check("check-plain")
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_a_display_helper_that_cannot_be_read_is_red(self):
        self.sign()
        with open(SCRIPT, encoding="utf-8") as f:
            text = f.read()
        function = text[text.index("no_debug_words() {"):text.index("\ncheck_nested() {")]
        r = run("/bin/bash", "-c", function + '\nno_debug_words "$1" --a-word', "-", self.path("Contents/MacOS/None"))
        self.assertEqual(r.returncode, 1)
        self.assertIn("cannot search", r.stderr)

    def test_bundle_sh_takes_the_memory_tool_only_when_asked(self):
        """#3419: its own block of bundle.sh behind the lines that empty the app folder, run in a made-up checkout."""
        with open(os.path.join(SCRIPTS, "bundle.sh"), encoding="utf-8") as f:
            text = f.read()
        fresh = text[text.index('APP="$ROOT/dist/Prosper.app"\n'):text.index('cp "$ROOT/scripts/Info.plist"')]
        block = text[text.index("# #3419:"):text.index("# #2625:")]
        rest = text.replace(block, "").replace(text[text.index("# #3363: the memory tool"):text.index("# Sign the app last (seals")], "")
        self.assertNotIn("ProsperMemoryTool", rest, "this block takes it along, and the check after the last signature looks at it")
        self.assertNotIn("PROSPER_MEMORY_TOOL", rest)
        self.assertNotIn("ProcessLabPractice", rest, "#3557: the same two places")
        self.assertLess(text.index(block), text.index('if [[ "$NOTARIZE" == 1 ]]; then\n  # --- Developer ID'), "before the app is sealed")
        root = os.path.join(os.path.dirname(self.app), "checkout")
        built, there = os.path.join(root, "app/.build/release/ProsperMemoryTool"), os.path.join(root, "dist/Prosper.app", MEMORY_TOOL)
        practice, lies = os.path.join(root, "app/.build/release/ProcessLabPracticeApp"), os.path.join(root, "dist/Prosper.app", PRACTICE)
        os.makedirs(os.path.dirname(there))
        head = "set -euo pipefail\nROOT=$1; PROFILE=release; SIGN_FLAGS=(--force --sign - --options runtime)\n"

        def bundle(value, head=head):
            env = {"PATH": "/usr/bin:/bin", **({} if value is None else {"PROSPER_MEMORY_TOOL": value})}
            return subprocess.run(["/bin/bash", "-c", head + fresh + block + "echo went on\n", "-", root], env=env, capture_output=True, text=True)

        def assertEnds(r, said):
            self.assertEqual((r.returncode, r.stdout), (1, ""), "it ends the bundling")
            self.assertIn(said, r.stderr)

        assertEnds(bundle("1"), f"error: {built} not found.")
        self.assertEqual(bundle(None).returncode, 0, "not asked for and not built")
        os.makedirs(os.path.dirname(built))
        shutil.copy(self.exe, built)
        os.chmod(built, 0o644)
        assertEnds(bundle("1"), f"error: {built} not found.")
        os.chmod(built, 0o755)
        assertEnds(bundle("1"), f"error: {practice} not found.")   # #3557: the tool is there, the practice program is not
        shutil.copy(self.exe, practice)
        for value in [None, "", "0", "01", "11", " 1", "yes", "true"]:
            os.makedirs(os.path.dirname(there), exist_ok=True)
            shutil.copy(self.exe, there)   # from a bundle before
            shutil.copy(self.exe, lies)
            r = bundle(value)
            self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "went on\n", ""), value)
            self.assertEqual(os.listdir(os.path.dirname(there)), [], value)
        r = bundle("1")
        self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "went on\n", ""))
        self.assertEqual(sorted(os.listdir(os.path.dirname(there))), ["ProcessLabPractice", "ProsperMemoryTool"])
        told = codesign("-dv", there).stderr
        self.assertIn("Identifier=ProsperMemoryTool\n", told, "MemoryToolClient asks for it")
        self.assertRegex(told, r"flags=\S*runtime")
        told = codesign("-dv", lies).stderr
        self.assertIn("Identifier=ProcessLabPractice\n", told, "#3557: not the name of its target")
        self.assertRegex(told, r"flags=\S*runtime")
        self.assertEqual(codesign("-d", "--entitlements", "-", "--xml", lies).stdout, "")
        # A signature that fails (here: rights from a file that is not there) ends it and says why.
        r = bundle("1", head.replace("runtime)", "runtime --entitlements /nonexistent/e.plist)"))
        assertEnds(r, "error: codesign ProsperMemoryTool failed.")
        self.assertIn("  codesign(memory tool): ", r.stderr)
        failing = """codesign() { [[ "${*: -1}" != */ProcessLabPractice ]] || { echo "made up" >&2; return 1; }; /usr/bin/codesign "$@"; }\n"""
        r = bundle("1", head + failing)
        assertEnds(r, "error: codesign ProcessLabPractice failed.")
        self.assertIn("  codesign(practice program): made up\n", r.stderr)

    def test_no_workflow_and_no_other_script_asks_for_the_memory_tool_yet(self):
        """#3419. Before release.yml sets PROSPER_MEMORY_TOOL, in this order: sec-1's yes; the planted faults of #3053 (m11, m12), #3210,
        #3390, #3392, #3396, #3397, #3401, #3407, #3411, #3418, #3419, #3420, #3422, #3425, #3426 and #3363 killed; the words of a debug
        build looked for in a real release build, a debug build beside it. docs/process-lab-tool.md has the whole list. Done: #3420, and
        the looks after the last signature and in the preflight (#3363)."""
        workflows, seen = os.path.join(os.path.dirname(SCRIPTS), ".github/workflows"), []
        for folder in [workflows, SCRIPTS]:
            for name in sorted(os.listdir(folder)):
                if name.endswith((".yml", ".yaml", ".sh")):
                    with open(os.path.join(folder, name), encoding="utf-8") as f:
                        if "PROSPER_MEMORY_TOOL" in f.read():
                            seen.append(name)
        self.assertIn("release.yml", os.listdir(workflows))
        self.assertEqual(seen, ["bundle.sh", "nested-entitlements.sh"], "the block that reads it, and a comment")

    def check_tool(self, how, *before, team="TEAM123456", switch=None, name="check_memory_tool"):
        """#3363: check_memory_tool of bundle.sh itself. `before`: lines ahead of it, as a made-up codesign. #3557: or the other one."""
        with open(os.path.join(SCRIPTS, "bundle.sh"), encoding="utf-8") as f:
            text = f.read()
        function = text[text.index(name + "() {"):]
        function = function[:function.index("\n}\n") + 3]
        lines = ["set -euo pipefail", "APP=$1; TEAM_ID=$2", *before, function, f"{name} {how} || exit 1", "echo went on"]
        env = {"PATH": "/usr/bin:/bin", **({} if switch is None else {"PROSPER_MEMORY_TOOL": switch})}
        return subprocess.run(["/bin/bash", "-c", "\n".join(lines), "-", self.app, team], env=env, capture_output=True, text=True)

    def assertToolEnds(self, r, said):
        self.assertEqual((r.returncode, "went on" in r.stdout), (1, False), r.stderr)
        self.assertIn(f"error: ProsperMemoryTool {said}\n", r.stderr)

    def name_tool(self, *flags, identifier="ProsperMemoryTool", keys=None):
        self.resign(MEMORY_TOOL, {DEBUGGER: True} if keys is None else keys, "--identifier", identifier, *(flags or ("--options", "runtime")))

    def test_bundle_sh_checks_the_memory_tool_by_the_rule_prosper_proves_it_by(self):
        no_rule, no_runtime = "does not meet the rule by which Prosper proves it (PortKeeper.systemSigned).", "lacks the hardened runtime."
        self.name_tool()
        self.assertToolEnds(self.check_tool("release"), no_rule)   # the name is right, the team is nobody's: signed ad hoc
        self.assertToolEnds(self.check_tool("release", team=""), no_rule)
        # A certificate of a team is not to be had here: a codesign that notes the rule and asks for its last part alone.
        asked = os.path.join(os.path.dirname(self.app), "asked")
        stub = f"""codesign() {{
          if [[ "$2" == -R=* ]]; then printf '%s' "${{2#-R=}}" > '{asked}'; /usr/bin/codesign "$1" -R="${{2##* and }}" "$3"; else /usr/bin/codesign "$@"; fi; }}"""
        r = self.check_tool("release", stub)
        self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "went on\n", ""))
        with open(asked, encoding="utf-8") as f:
            rule = f.read()
        self.assertEqual(run("/usr/bin/csreq", "-r=" + rule, "-t").returncode, 0, "macOS can read it")
        with open(os.path.join(os.path.dirname(SCRIPTS), "app/Sources/CCPoolKeeperCore/PortKeeper.swift"), encoding="utf-8") as f:
            theirs = re.findall(r'^        let text = "(anchor apple generic .*)"$', f.read(), re.M)
        self.assertEqual(len(theirs), 1)
        with open(os.path.join(os.path.dirname(SCRIPTS), "app/Sources/ProcessMemoryToolAppSide/MemoryToolClient.swift"), encoding="utf-8") as f:
            name = re.search(r'static let identifier = "(\w+)"', f.read()).group(1)
        self.assertEqual(rule, theirs[0].replace('\\"', '"').replace("\\(team)", "TEAM123456").replace("\\(identifier)", name))
        self.name_tool(identifier="ProsperMemoryTool.other")
        self.assertToolEnds(self.check_tool("release", stub), no_rule)
        for flags in [("--options", "library"), ("--options", "0")]:
            self.name_tool(*flags)
            self.assertToolEnds(self.check_tool("release", stub), no_runtime)
        self.name_tool("--options", "library,runtime")
        self.assertEqual(self.check_tool("release", stub).returncode, 0)

    def test_bundle_sh_says_what_it_cannot_check_without_a_team(self):
        self.name_tool("--options", "0")
        r = self.check_tool("plain", team="")
        self.assertEqual((r.returncode, r.stderr), (0, ""))
        self.assertIn("Without a team nobody can tell whose it is", r.stdout)
        self.name_tool(identifier="other")
        self.assertToolEnds(self.check_tool("plain", team=""), "is not signed under the name ProsperMemoryTool.")

    def test_bundle_sh_checks_the_memory_tool_only_when_it_is_there(self):
        os.remove(self.path(MEMORY_TOOL))
        for how in ["release", "plain"]:
            for switch in [None, "", "0"]:
                r = self.check_tool(how, switch=switch)
                self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "went on\n", ""), how)
            r = self.check_tool(how, switch="1")
            self.assertEqual((r.returncode, r.stdout), (1, ""), "asked for and not there")

    def test_the_preflight_of_a_release_looks_at_the_memory_tool_when_it_is_there(self):
        """#3363: the part of release.yml itself, as its shell runs it."""
        with open(os.path.join(os.path.dirname(SCRIPTS), ".github/workflows/release.yml"), encoding="utf-8") as f:
            text = f.read()
        part = text[text.index("          # #3363: the memory tool"):text.index('          KEYFILE="$RUNNER_TEMP')]
        self.assertGreater(text.index(part), text.index("- name: Notarize + staple\n"))

        def preflight(red=None):
            r = subprocess.run(["/bin/bash", "-e", "-c", "APP=$1\n" + part + "echo passed\n", "-", self.app], capture_output=True, text=True)
            if red is None:
                self.assertEqual((r.returncode, r.stdout), (0, "passed\n"), r.stderr)
            else:
                self.assertEqual(r.returncode, 1, r.stdout)
                self.assertTrue(r.stdout.startswith("::error::ProsperMemoryTool "), r.stdout)
                self.assertIn(red, r.stdout)

        self.name_tool()
        preflight()
        self.name_tool(identifier="ProsperMemoryTool.other")
        preflight("is not signed as ProsperMemoryTool: Identifier=ProsperMemoryTool.other")
        self.name_tool("--options", "library")
        preflight("lacks the Hardened Runtime")
        for keys in [{}, {DEBUGGER: False}, {JIT: True}, {DEBUGGER: True, JIT: True}, {DEBUGGER: True, "com.apple.security.get-task-allow": True},
                     {DEBUGGER: True, GROUP: ["TEAM.x"]}, {DEBUGGER: "true"}]:
            self.name_tool(keys=keys)
            preflight("must carry the debugger right and no other")
        codesign("--remove-signature", self.path(MEMORY_TOOL))
        preflight("is not signed as")
        os.remove(self.path(MEMORY_TOOL))
        preflight()

    def test_build_sh_looks_at_the_sdk_of_the_memory_tool(self):
        with open(os.path.join(SCRIPTS, "build.sh"), encoding="utf-8") as f:
            programs = re.search(r"^for bin in (.*); do$", f.read(), re.M).group(1).split()
        self.assertIn("ProsperMemoryTool", programs)
        self.assertIn("ProcessLabPracticeApp", programs, "#3557: by the name it is built under")
        self.assertEqual(len(programs), len(set(programs)))

    def test_the_memory_tool_has_the_debugger_right_and_no_other(self):
        self.sign()
        self.assertEqual(self.check().returncode, 0)
        with open(os.path.join(SCRIPTS, "ProsperMemoryTool.entitlements"), "rb") as f:
            self.assertEqual(plistlib.load(f), {DEBUGGER: True})
        others = ["com.apple.security.get-task-allow", "com.apple.security.cs.disable-library-validation",
                  "com.apple.security.cs.allow-unsigned-executable-memory", "com.apple.security.cs.allow-dyld-environment-variables",
                  "com.apple.security.cs.disable-executable-page-protection", *sorted(FOUR)]
        for keys in [{}, {DEBUGGER: False}, *({DEBUGGER: True, other: True} for other in others)]:
            self.resign(MEMORY_TOOL, keys)
            self.seal()
            self.assertRed(f"error: {MEMORY_TOOL} carries entitlements [", f"], the table says [{DEBUGGER}].")
            self.assertEqual(self.rights(MEMORY_TOOL), set(keys), "it was really signed so")

    def test_the_debugger_right_on_any_other_program_is_red(self):
        with open(SCRIPT, encoding="utf-8") as f:
            text = f.read()
        self.assertEqual([line for line in text.split("\n") if "$DEBUGGER" in line], [f"{MEMORY_TOOL}|{MEMORY_TOOL}|$DEBUGGER"])
        self.assertEqual(text.count(DEBUGGER), 1)
        self.sign()
        for rel, own in WANT.items():
            if rel == MEMORY_TOOL or rel.endswith(("/Sparkle", "/llama")):   # codesign gives a library no right
                continue
            self.resign(rel, {DEBUGGER: True, **{k: True for k in own}})
            self.assertIn(DEBUGGER, self.rights(rel), rel)
            self.assertRed(f"error: {rel} carries entitlements [")
            self.resign(rel, {k: True for k in own})
        codesign("--force", "--sign", "-", self.path(SPARKLE))
        self.seal()
        r = self.check()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.seal_with({**{k: True for k in FOUR}, DEBUGGER: True})
        self.assertRed(f"error: {MAIN} carries entitlements [")

    def name_practice(self, *flags, identifier="ProcessLabPractice", keys=None):
        rights = [] if keys is None else ["--entitlements", os.path.join(os.path.dirname(self.app), "p.plist")]
        if rights:
            with open(rights[1], "wb") as f:
                plistlib.dump(keys, f)
        codesign("--force", "--sign", "-", "--identifier", identifier, *(flags or ("--options", "runtime")), *rights, self.path(PRACTICE))

    def test_any_right_on_the_practice_program_is_red(self):
        self.sign()
        self.assertEqual(self.rights(PRACTICE), set())
        for key in ["com.apple.security.get-task-allow", "com.apple.security.cs.disable-library-validation",
                    "com.apple.security.cs.allow-dyld-environment-variables", "com.apple.security.app-sandbox", DEBUGGER, *sorted(FOUR)]:
            self.name_practice(keys={key: True})
            self.seal()
            self.assertEqual(self.rights(PRACTICE), {key}, "it was really signed so")
            self.assertRed(f"error: {PRACTICE} carries entitlements [{key}], the table says [].")
            self.assertRed(f"error: {PRACTICE} carries entitlements [{key}], the table says [].", mode="check-plain")
        self.name_practice()
        self.seal()
        self.assertEqual(self.check().returncode, 0)

    def test_a_word_of_the_sample_hosts_in_the_practice_program_is_red_for_a_release(self):
        """#3557: also a debug word of another program. The list is held against the sources of the two sample hosts."""
        def source(rel):
            with open(os.path.join(os.path.dirname(SCRIPTS), "app/Sources", rel), encoding="utf-8") as f:
                return f.read()
        with open(SCRIPT, encoding="utf-8") as f:
            line = re.search(r"^PRACTICE_WORDS=\(.*\)$", f.read(), re.M).group(0)
        listed = run("/bin/bash", "-c", line + "\nprintf '%s\\n' \"${PRACTICE_WORDS[@]}\"").stdout.splitlines()
        host, other = source("MemoryPractice/main.c"), source("MemoryPracticeTool/main.swift")
        started = re.findall(r'argv\[i\], "([^"]*)"', host) + re.findall(r'"(--[^"]*)"', other)
        self.assertEqual(len(started), 6)
        says = re.findall(r'wrong = "([^"]*)";', host) + re.findall(r'"(no clean-up [^"]*)"', other)
        self.assertEqual(sorted(listed), sorted(started + says), "every word they are started with or hand on, and what each says to a wrong order")
        self.assertGreater(min(map(len, says)), 15, "too long for the code")
        for word in [*listed, "--any-parent", "--made-up-memory-asker", "--make-a-real-display"]:
            self.sign()
            self.with_word(PRACTICE, word)
            self.assertRed(f"{PRACTICE} contains {word}: ", f"error: {PRACTICE} holds a word of a sample host of the tests or of a debug build.")
        self.with_word(PRACTICE, "--any-other")
        self.assertEqual(self.check().returncode, 0)
        self.with_word(PRACTICE, "--hand-port")
        codesign("--force", "--deep", "--preserve-metadata=identifier", "--sign", "-", self.app)
        r = self.check("check-plain")
        self.assertEqual(r.returncode, 0, "a build on a Mac of our own: " + r.stderr)

    def check_practice(self, how, *before, **more):
        return self.check_tool(how, *before, name="check_practice_program", **more)

    def assertPracticeEnds(self, r, said):
        self.assertEqual((r.returncode, r.stdout), (1, ""), r.stderr)
        self.assertIn(f"error: ProcessLabPractice {said}\n", r.stderr)

    def test_bundle_sh_has_the_practice_program_exactly_when_it_was_asked_for(self):
        self.name_practice()
        for how in ["release", "plain"]:
            for switch in [None, "", "0", "11"]:
                self.assertPracticeEnds(self.check_practice(how, switch=switch), "is in a bundle that was made without PROSPER_MEMORY_TOOL=1.")
        os.remove(self.path(PRACTICE))
        for how in ["release", "plain"]:
            self.assertPracticeEnds(self.check_practice(how, switch="1"), "is missing from a bundle made with PROSPER_MEMORY_TOOL=1.")
            for switch in [None, "", "0"]:
                r = self.check_practice(how, switch=switch)
                self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "went on\n", ""), how)

    def test_bundle_sh_looks_at_the_practice_program_after_the_last_signature(self):
        with open(os.path.join(SCRIPTS, "bundle.sh"), encoding="utf-8") as f:
            text = f.read()
        for how in ["release", "plain"]:
            self.assertEqual(text.count(f"\n  check_memory_tool {how} || exit 1\n  check_practice_program {how} || exit 1\n"), 1)
        last = max(m.start() for m in re.finditer(r'codesign (?:"\$\{SIGN_FLAGS|--force)', text))
        self.assertLess(last, text.index("  check_practice_program plain || exit 1"))
        no_rule, no_runtime = "is not signed by our team under the name ProcessLabPractice.", "lacks the hardened runtime."
        self.name_practice()
        self.assertPracticeEnds(self.check_practice("release", switch="1"), no_rule)   # signed ad hoc: the team is nobody's
        asked = os.path.join(os.path.dirname(self.app), "asked")
        stub = f"""codesign() {{
          if [[ "$2" == -R=* ]]; then printf '%s' "${{2#-R=}}" > '{asked}'; /usr/bin/codesign "$1" -R="${{2##* and }}" "$3"; else /usr/bin/codesign "$@"; fi; }}"""
        r = self.check_practice("release", stub, switch="1")
        self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "went on\n", ""))
        with open(asked, encoding="utf-8") as f:
            rule = f.read()
        self.assertEqual(rule, 'anchor apple generic and certificate leaf[subject.OU] = "TEAM123456" and identifier "ProcessLabPractice"')
        self.assertEqual(run("/usr/bin/csreq", "-r=" + rule, "-t").returncode, 0, "macOS can read it")
        for flags in [("--options", "library"), ("--options", "0")]:
            self.name_practice(*flags)
            self.assertPracticeEnds(self.check_practice("release", stub, switch="1"), no_runtime)
        self.name_practice("--options", "library,runtime")
        self.assertEqual(self.check_practice("release", stub, switch="1").returncode, 0)
        self.name_practice("--options", "0")
        r = self.check_practice("plain", switch="1", team="")
        self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "went on\n", ""))
        self.name_practice(identifier="ProcessLabPracticeApp")
        self.assertPracticeEnds(self.check_practice("release", stub, switch="1"), no_rule)
        self.assertPracticeEnds(self.check_practice("plain", switch="1", team=""), "is not signed under the name ProcessLabPractice.")

    def test_the_preflight_of_a_release_looks_at_the_practice_program(self):
        """#3557: the part of release.yml itself, as its shell runs it."""
        with open(os.path.join(os.path.dirname(SCRIPTS), ".github/workflows/release.yml"), encoding="utf-8") as f:
            text = f.read()
        part = text[text.index("          # #3557: the practice program"):text.index("          # #3363: the memory tool")]
        self.assertGreater(text.index(part), text.index("- name: Notarize + staple\n"))
        self.assertLess(text.index(part), text.index("xcrun notarytool submit"))

        def preflight(red=None):
            r = subprocess.run(["/bin/bash", "-e", "-c", "APP=$1\n" + part + "echo passed\n", "-", self.app], capture_output=True, text=True)
            if red is None:
                self.assertEqual((r.returncode, r.stdout), (0, "passed\n"), r.stderr)
            else:
                self.assertEqual(r.returncode, 1, r.stdout)
                self.assertTrue(r.stdout.startswith("::error::ProcessLabPractice "), r.stdout)
                self.assertIn(red, r.stdout)

        self.name_practice()
        preflight()
        self.name_practice(identifier="ProcessLabPracticeApp")
        preflight("not signed as ProcessLabPractice: Identifier=ProcessLabPracticeApp")
        self.name_practice("--options", "library")
        preflight("lacks the Hardened Runtime")
        for keys in [{JIT: True}, {"com.apple.security.get-task-allow": True}, {DEBUGGER: False}]:
            self.name_practice(keys=keys)
            preflight("carries entitlements")
        self.name_practice()
        os.rename(self.path(MEMORY_TOOL), os.path.join(os.path.dirname(self.app), "away"))
        preflight("is in the bundle without ProsperMemoryTool")
        os.remove(self.path(PRACTICE))
        preflight()
        os.rename(os.path.join(os.path.dirname(self.app), "away"), self.path(MEMORY_TOOL))
        preflight("is missing or not signed as")

    def test_a_bundle_without_the_memory_tool_passes(self):
        os.remove(self.path(MEMORY_TOOL))
        self.sign()
        r = self.check()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn(f"{len(WANT) - 1} nested programs", r.stdout)

    def test_the_memory_tool_of_a_plain_build_has_no_right(self):
        """Self-signed and ad hoc: the last pass of bundle.sh over the whole app takes every right away."""
        self.resign(MEMORY_TOOL, {DEBUGGER: True})
        self.assertRed(f"error: {MEMORY_TOOL} carries entitlements [{DEBUGGER}], the table says [].", mode="check-plain")
        self.with_word(MEMORY_TOOL, "--made-up-memory-asker")
        codesign("--force", "--deep", "--preserve-metadata=identifier", "--sign", "-", self.app)
        r = self.check("check-plain")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.rights(MEMORY_TOOL), set())

    def test_a_debug_word_in_the_memory_tool_is_red_for_a_release(self):
        self.sign()
        for word, is_red in [("--any-parent", True), ("--made-up-memory-asker", True), ("--make-a-real-display", False)]:
            self.with_word(MEMORY_TOOL, word)
            self.resign(MEMORY_TOOL, {DEBUGGER: True})
            self.seal()
            if is_red:
                self.assertRed(f"{MEMORY_TOOL} contains {word}: a debug build of it must not ship.")
            else:
                r = self.check()
                self.assertEqual(r.returncode, 0, "each program with its own words: " + r.stderr)
        self.sign()
        self.with_word("Contents/MacOS/ProsperAppStage", "--made-up-memory-asker")
        self.with_word(MEMORY_TOOL, "--any-other")
        self.resign(MEMORY_TOOL, {DEBUGGER: True})
        self.seal()
        r = self.check()
        self.assertEqual(r.returncode, 0, r.stderr)
        with open(os.path.join(os.path.dirname(SCRIPTS), "app/Sources/ProcessMemoryToolCore/LabProgram.swift"), encoding="utf-8") as f:
            words = re.findall(r'"(--[^"]*)"', f.read())
        with open(SCRIPT, encoding="utf-8") as f:
            listed = re.search(r"^MEMORY_TOOL_WORDS=\((.*)\)$", f.read(), re.M).group(1).split()
        self.assertEqual(sorted(listed), sorted(words), "every word LabProgram knows")
        self.assertGreater(max(map(len, words)), 15, "one is too long for the code")

    def seal_with(self, keys):
        """The app sealed again with these rights on its own program."""
        self.resign("", keys, "--options", "runtime")

    def test_the_apps_own_program_has_the_four_and_no_other(self):
        self.sign()
        four = {k: True for k in FOUR}
        for keys in [{}, {JIT: True}, {**four, "com.apple.security.cs.debugger": True},
                     {**four, "com.apple.security.get-task-allow": True}, {**four, AUDIO: False}]:
            self.seal_with(keys)
            self.assertRed(f"error: {MAIN} carries entitlements [")
        self.seal_with(four)
        self.assertEqual(self.check().returncode, 0)

    def test_the_keychain_group_goes_with_the_profile(self):
        self.sign()
        with_group = {**{k: True for k in FOUR}, GROUP: ["TEAM.eu.illegible.prosper"]}
        self.seal_with(with_group)
        self.assertRed(f"error: {MAIN} carries entitlements [", GROUP)
        with open(self.path("Contents/embedded.provisionprofile"), "w") as f:
            f.write("made up")
        self.seal_with(with_group)
        r = self.check()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.seal()   # the profile is there, the second seal of bundle.sh failed
        self.assertRed(f"error: {MAIN} carries entitlements [")

    def test_a_plain_app_with_rights_is_red(self):
        codesign("--force", "--deep", "--preserve-metadata=identifier", "--sign", "-", self.app)
        self.seal()
        self.assertRed(f"error: {MAIN} carries entitlements [", mode="check-plain")

    def test_an_unknown_program_is_red(self):
        self.sign()
        shutil.copy(self.exe, self.path("Contents/MacOS/NewHelper"))
        codesign("--force", "--sign", "-", self.path("Contents/MacOS/NewHelper"))
        self.seal()
        self.assertRed("error: Contents/MacOS/NewHelper is not in the table")

    def test_an_unsigned_program_is_red(self):
        self.sign()
        codesign("--remove-signature", self.path("Contents/Resources/dch"))
        self.seal()
        self.assertRed("error: Contents/Resources/dch is not signed")

    def test_a_seal_older_than_its_programs_is_red(self):
        self.sign()
        codesign("--force", "--sign", "-", "--identifier", "other", self.path(HELPER))
        self.assertRed("does not verify")

    def test_a_folder_without_programs_is_red(self):
        shutil.rmtree(self.path("Contents"))
        self.assertRed("no nested program found")

    def test_a_plain_build_carries_none(self):
        self.assertRed(f"error: {HELPER} carries entitlements [", mode="check-plain")
        codesign("--force", "--deep", "--preserve-metadata=identifier", "--sign", "-", self.app)
        r = self.check("check-plain")
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_bundle_sh_signs_seals_and_checks_in_order(self):
        with open(os.path.join(SCRIPTS, "bundle.sh"), encoding="utf-8") as f:
            text = f.read()
        notarized, plain = text[text.index('BASE_ENT="$(mktemp'):].split("\nelse\n  # --- Self-signed", 1)
        order = ['--deep --preserve-metadata=identifier --entitlements "$BASE_ENT" "$APP"',
                 'nested-entitlements.sh" sign "$APP" "${SIGN_FLAGS[@]}"',
                 'codesign "${SIGN_FLAGS[@]}" --entitlements "$BASE_ENT" "$APP"',
                 'if [[ -f "$PROFILE_SRC" ]]; then',
                 '--entitlements "$APP_ENT" "$APP"',
                 '\n  bash "$ROOT/scripts/nested-entitlements.sh" check "$APP"\n',
                 '\n  check_memory_tool release || exit 1\n']
        at = [notarized.find(s) for s in order]
        self.assertNotIn(-1, at)
        self.assertEqual(at, sorted(at))
        self.assertIn('\n  bash "$ROOT/scripts/nested-entitlements.sh" check-plain "$APP"\n  check_memory_tool plain || exit 1\n', plain)


if __name__ == "__main__":
    unittest.main()
