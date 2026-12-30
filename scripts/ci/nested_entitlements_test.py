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
FOUR = {JIT, EVENTS, CALENDARS, AUDIO}
SPARKLE = "Contents/Frameworks/Sparkle.framework"
LLAMA = "Contents/Frameworks/llama.framework"
HELPER = "Contents/MacOS/ProsperHelper"
PROCESS_HELPER = "Contents/MacOS/ProsperProcessHelper"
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
        part = notarized[notarized.index("  # #3322: after the last"):notarized.index('  echo "Signed for notarization.')]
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
        part = text[text.index("          # #3322: the root helper of Process Inspector"):text.index('          KEYFILE="$RUNNER_TEMP')]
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
        r = run("/bin/bash", "-c", function + '\nno_debug_words "$1"', "-", self.path("Contents/MacOS/None"))
        self.assertEqual(r.returncode, 1)
        self.assertIn("cannot search", r.stderr)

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
                 '\n  bash "$ROOT/scripts/nested-entitlements.sh" check "$APP"\n']
        at = [notarized.find(s) for s in order]
        self.assertNotIn(-1, at)
        self.assertEqual(at, sorted(at))
        self.assertIn('\n  bash "$ROOT/scripts/nested-entitlements.sh" check-plain "$APP"\n', plain)


if __name__ == "__main__":
    unittest.main()
