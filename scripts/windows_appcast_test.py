#!/usr/bin/env python3
"""Self-test for windows_appcast.py (#2581): python3 -I -B scripts/windows_appcast_test.py

Signs with the public RFC 8032 section 7.1 test keys only (never a real key), in a throwaway temp folder. Needs an
OpenSSL 3 on PATH (or $OPENSSL), as the release job's ubuntu-latest runner has; nothing is skipped without it.
"""

import base64
import os
import plistlib
import shutil
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import windows_appcast as wa  # noqa: E402

SP = "{" + wa.SPARKLE + "}"

# RFC 8032, section 7.1, TEST 1 (empty message) and TEST 2 (one byte 0x72).
SEED1 = bytes.fromhex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60")
PUB1 = bytes.fromhex("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a")
SIG1 = bytes.fromhex("e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065"
                     "224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b")
SEED2 = bytes.fromhex("4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb")
PUB2 = bytes.fromhex("3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c")
SIG2 = bytes.fromhex("92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da"
                     "085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00")

URL = "https://github.com/example/prosper/releases/download/v2.90.0-beta.1/Prosper-Setup-2.90.0-beta.1.exe"


def b64(data):
    return base64.b64encode(data).decode()


class Base(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="winappcast-test-")
        self.addCleanup(shutil.rmtree, self.dir, True)

    def file(self, name, data):
        path = os.path.join(self.dir, name)
        with open(path, "wb") as fh:
            fh.write(data)
        return path

    def plist(self, pub):
        return self.file("Info.plist", plistlib.dumps({"SUPublicEDKey": b64(pub)}))


class SigningTests(Base):
    def test_rfc8032_vectors_through_openssl(self):
        # TEST 1 signs the empty message, which `openssl pkeyutl -rawin` cannot read (an installer is never empty),
        # so only its key pair is checked here.
        self.assertEqual(wa.public_key_of(SEED1), PUB1)
        self.assertEqual(wa.public_key_of(SEED2), PUB2)
        self.assertEqual(wa.sign(SEED2, self.file("r", b"\x72")), SIG2)

    def test_verify_accepts_the_signature_and_rejects_a_changed_file_or_key(self):
        path = self.file("r", b"\x72")
        self.assertTrue(wa.verify(PUB2, path, SIG2))
        self.assertFalse(wa.verify(PUB1, path, SIG2))
        self.assertFalse(wa.verify(PUB2, self.file("s", b"\x73"), SIG2))
        self.assertFalse(wa.verify(PUB2, path, SIG2[:63]))


class FakeOpensslTests(Base):
    """The checks on what openssl returns, with a stand-in openssl script ($OPENSSL)."""

    def fake(self, out_hex, code):
        out = self.file("fake-out", bytes.fromhex(out_hex))
        path = self.file("openssl", f"#!/bin/sh\ncat '{out}'\necho fake-error >&2\nexit {code}\n".encode())
        os.chmod(path, 0o755)
        saved = os.environ.get("OPENSSL")
        os.environ["OPENSSL"] = path
        self.addCleanup(lambda: os.environ.__setitem__("OPENSSL", saved) if saved else os.environ.pop("OPENSSL", None))

    def test_a_failing_openssl_is_an_error_even_with_output(self):
        self.fake(SIG2.hex(), 1)
        with self.assertRaisesRegex(wa.AppcastError, "openssl pkeyutl exited 1: fake-error"):
            wa.sign(SEED2, self.file("r", b"\x72"))

    def test_a_short_signature_is_refused(self):
        self.fake("0102", 0)
        with self.assertRaisesRegex(wa.AppcastError, "2-byte signature"):
            wa.sign(SEED2, self.file("r", b"\x72"))

    def test_an_unexpected_public_key_encoding_is_refused(self):
        self.fake("0102", 0)
        with self.assertRaisesRegex(wa.AppcastError, "unexpected public key encoding"):
            wa.public_key_of(SEED2)


class DecodeSeedTests(unittest.TestCase):
    def test_seed_form(self):
        self.assertEqual(wa.decode_seed(b64(SEED1)), SEED1)

    def test_seed_form_with_line_breaks_and_spaces(self):
        text = b64(SEED1)
        self.assertEqual(wa.decode_seed(" " + text[:20] + "\n" + text[20:] + "\n"), SEED1)

    def test_seed_plus_public_key_form(self):
        self.assertEqual(wa.decode_seed(b64(SEED1 + PUB1)), SEED1)

    def test_seed_plus_a_foreign_public_key_is_refused(self):
        with self.assertRaisesRegex(wa.AppcastError, "not the first half's public key"):
            wa.decode_seed(b64(SEED1 + PUB2))

    def test_legacy_96_byte_form_is_refused(self):
        with self.assertRaisesRegex(wa.AppcastError, "96-byte legacy"):
            wa.decode_seed(b64(bytes(64) + PUB1))

    def test_other_lengths_empty_and_non_base64_are_refused(self):
        with self.assertRaisesRegex(wa.AppcastError, "decodes to 31 bytes"):
            wa.decode_seed(b64(SEED1[:31]))
        with self.assertRaisesRegex(wa.AppcastError, "is empty"):
            wa.decode_seed(" \n")
        with self.assertRaisesRegex(wa.AppcastError, "not base64"):
            # Valid base64 ("ABCDEF") with one stray character: refused, never decoded around.
            wa.decode_seed("QUJD!REVG")


INT_MAX = 2 ** 31 - 1


# A port of WinSparkle 0.9.4's version comparison (src/updatechecker.cpp: ClassifyChar, SplitVersionString,
# UpdateChecker::CompareVersions, itself a port of Sparkle's SUStandardVersionComparator), reconstructed from memory of
# that source, not copied from it. WinSparkle offers an item only when CompareVersions(app build version, item
# sparkle:version) < 0. UpdaterTests.swift (WindowsUpdaterTests) holds the same port.
NUMBER, PERIOD, STRING = "number", "period", "string"


def classify(c):
    if c == ".":
        return PERIOD
    if "0" <= c <= "9":
        return NUMBER
    return STRING


def split_version(version):
    """Runs of one class; every period is a run of its own ("1.20rc3" -> 1 . 20 rc 3, "1..2" -> 1 . . 2)."""
    if not version:
        return []
    parts, run, prev = [], version[0], classify(version[0])
    for c in version[1:]:
        kind = classify(c)
        if kind != prev or prev == PERIOD:
            parts.append(run)
            run = c
        else:
            run += c
        prev = kind
    parts.append(run)
    return parts


def atoi(run):
    """MSVC atoi on a run of digits: past INT_MAX it returns INT_MAX."""
    return min(int(run), INT_MAX)


def compare_versions(a, b):
    """<0, 0 or >0 as WinSparkle's CompareVersions(a, b)."""
    pa, pb = split_version(a), split_version(b)
    for x, y in zip(pa, pb):
        tx, ty = classify(x[0]), classify(y[0])
        if tx == ty:
            if tx == STRING and x != y:
                return -1 if x < y else 1
            if tx == NUMBER and atoi(x) != atoi(y):
                return -1 if atoi(x) < atoi(y) else 1
        elif tx != STRING and ty == STRING:
            return 1    # 1.2.0 > 1.2rc1
        elif tx == STRING:
            return -1   # 1.2rc1 < 1.2.0
        else:
            return 1 if tx == NUMBER else -1  # a number against a period
    if len(pa) == len(pb):
        return 0
    longer, sign = (pa, 1) if len(pa) > len(pb) else (pb, -1)
    if classify(longer[min(len(pa), len(pb))][0]) == STRING:
        return -sign  # 1.5 > 1.5b3: the longer one is a pre-release
    return sign       # 1.5.1 > 1.5


def legacy_integer(version):
    """The single-integer sparkle:version before QA q1612: (MAJ*1e6 + MIN*1e3 + PAT)*1000 + PRE."""
    major, minor, patch, pre = wa.build_parts(version)
    return str((major * 1000000 + minor * 1000 + patch) * 1000 + pre)


class CompareVersionsPortTests(unittest.TestCase):
    """The port against the cases WinSparkle's own comments name."""

    def test_the_port_on_winsparkle_s_own_examples(self):
        self.assertEqual(split_version("1.20rc3"), ["1", ".", "20", "rc", "3"])
        self.assertEqual(split_version("1..2"), ["1", ".", ".", "2"])
        self.assertGreater(compare_versions("1.2.0", "1.2rc1"), 0)
        self.assertLess(compare_versions("1.2rc1", "1.2.0"), 0)
        self.assertGreater(compare_versions("1.5", "1.5b3"), 0)
        self.assertGreater(compare_versions("1.5.1", "1.5"), 0)
        self.assertLess(compare_versions("1.5", "1.5.1"), 0)
        self.assertEqual(compare_versions("1.10", "1.10"), 0)
        self.assertGreater(compare_versions("1.10", "1.9"), 0)

    def test_atoi_saturates_so_the_old_integers_past_int_max_compare_equal(self):
        # QA q1612: 2.147.483 and everything after it read as INT_MAX, so 2.199.0 never sees 2.200.0.
        self.assertEqual(compare_versions("2147483647", "2147483648"), 0)
        self.assertEqual(legacy_integer("2.199.0"), "2199000999")
        self.assertEqual(compare_versions(legacy_integer("2.199.0"), legacy_integer("2.200.0")), 0)
        self.assertEqual(compare_versions(legacy_integer("2.147.483"), legacy_integer("3.0.0")), 0)


class BuildVersionTests(unittest.TestCase):
    def test_the_dotted_form(self):
        self.assertEqual(wa.build_version("2.55.0-beta.1"), "2.55.0.1")
        self.assertEqual(wa.build_version("2.55.0-beta.2"), "2.55.0.2")
        self.assertEqual(wa.build_version("2.55.0"), "2.55.0.999")
        self.assertEqual(wa.build_version("2.54.0"), "2.54.0.999")
        self.assertEqual(wa.build_version("2.90.0-ci.1234"), "2.90.0.0")
        self.assertEqual(wa.build_version("2.90.0-beta.998"), "2.90.0.998")
        self.assertEqual(wa.build_version("2.90.0-rc.5"), "2.90.0.5")
        self.assertEqual(wa.build_version("9999.999.999"), "9999.999.999.999")
        self.assertEqual(wa.build_version("0.0.1"), "0.0.1.999")
        self.assertEqual(wa.build_version("1.2.3-x-y.7"), "1.2.3.7")
        self.assertEqual(wa.build_version("02.090.000-beta.007"), "2.90.0.7")

    def test_every_digit_run_fits_winsparkle_s_atoi(self):
        for version in ["9999.999.999", "9999.999.999-beta.998", "9999.999.999-ci.4294967296", "2.199.0",
                        "2.147.483", "0.0.0-ci.1"]:
            with self.subTest(version=version):
                runs = split_version(wa.build_version(version))
                self.assertEqual(len(runs), 7)
                self.assertEqual(runs[1::2], ["."] * 3)
                for run in runs[0::2]:
                    self.assertEqual(classify(run[0]), NUMBER)
                    self.assertLessEqual(int(run), INT_MAX)

    def test_winsparkle_orders_ci_beta_release_and_the_next_version(self):
        for chain in [
            ["2.90.0-ci.1234", "2.90.0-beta.1", "2.90.0-beta.2", "2.90.0-rc.3", "2.90.0", "2.91.0-ci.1", "2.91.0"],
            # Past 2.147.483, where the single integer saturated.
            ["2.147.483", "2.199.0-ci.9", "2.199.0-beta.1", "2.199.0-beta.998", "2.199.0", "2.199.1-ci.1",
             "2.200.0", "3.0.0-beta.1", "3.0.0", "10.0.0", "9999.999.999"],
            ["0.0.1", "0.1.0", "0.10.0", "1.0.0"],
        ]:
            builds = [wa.build_version(v) for v in chain]
            for (va, a), (vb, b) in zip(zip(chain, builds), zip(chain[1:], builds[1:])):
                with self.subTest(older=va, newer=vb):
                    self.assertLess(compare_versions(a, b), 0, f"{a} is not below {b}")
                    self.assertGreater(compare_versions(b, a), 0, f"{b} is not above {a}")
                    self.assertLess(wa.build_parts(va), wa.build_parts(vb))
        self.assertEqual(compare_versions(wa.build_version("2.90.0-ci.1"), wa.build_version("2.90.0-ci.2")), 0)

    def test_an_old_integer_item_outranks_the_dotted_versions_after_it(self):
        # Why merge_feed rewrites the published items: the old 2.90.0 item would be offered to a 2.91.0 install. From
        # 1.0.0 on the old integer's first run (at least 1000000999) is above any dotted MAJ (at most 9999).
        self.assertGreater(compare_versions(legacy_integer("2.90.0"), wa.build_version("2.91.0")), 0)
        self.assertGreater(compare_versions(legacy_integer("1.0.0"), wa.build_version("9999.999.999")), 0)

    def test_unusable_versions_are_refused(self):
        for bad in ["v2.90.0", "2.90", "", "2.90.0-beta.999", "2.90.0-beta.0", "2.90.0-rc", "2.1000.0", "2.1.1000",
                    "2.90.0-beta.0001", "10000.0.0", "2.90.0.1", "٢.90.0", "2.90.0-beta.١",
                    "2.90.0-ci.١", "2.90.0-١.7"]:
            with self.subTest(bad=bad), self.assertRaises(wa.AppcastError):
                wa.build_version(bad)


class AppcastXmlTests(unittest.TestCase):
    def item(self, version):
        root = ET.fromstring(wa.appcast_xml(version, URL, 12345, b64(SIG1)))
        items = root.find("channel").findall("item")
        self.assertEqual(len(items), 1)
        return items[0]

    def test_beta_item(self):
        item = self.item("2.90.0-beta.1")
        self.assertEqual(item.findtext(SP + "version"), "2.90.0.1")
        self.assertEqual(item.findtext(SP + "shortVersionString"), "2.90.0-beta.1")
        self.assertEqual(item.findtext(SP + "channel"), "beta")
        enc = item.find("enclosure")
        self.assertEqual(enc.get("url"), URL)
        self.assertEqual(enc.get("length"), "12345")
        self.assertEqual(enc.get(SP + "os"), "windows")
        self.assertEqual(enc.get(SP + "edSignature"), b64(SIG1))

    def test_stable_item_has_no_channel(self):
        item = self.item("2.90.0")
        self.assertEqual(item.findtext(SP + "version"), "2.90.0.999")
        self.assertTrue(item.find(SP + "channel") is None)


class MainTests(Base):
    def setUp(self):
        super().setUp()
        self.beta = os.path.join(self.dir, "appcast-windows-beta.xml")

    def run_main(self, secret, pub, version="2.90.0-beta.1", extra=()):
        setup = self.file("Prosper-Setup.exe", b"MZ fake installer bytes")
        out = os.path.join(self.dir, "appcast-windows.xml")
        os.environ["SPARKLE_PRIVATE_KEY"] = secret
        self.addCleanup(os.environ.pop, "SPARKLE_PRIVATE_KEY", None)
        rc = wa.main(["--installer", setup, "--version", version, "--url", URL, "--out", out,
                      "--beta-out", self.beta, "--plist", self.plist(pub)] + list(extra))
        return rc, setup, out

    def shorts(self, path):
        """(shortVersionString, sparkle:version) of every item of the feed at `path`, in feed order."""
        self.assertTrue(os.path.exists(path), f"{os.path.basename(path)} was not written")
        items = ET.parse(path).getroot().find("channel").findall("item")
        return [(i.findtext(SP + "shortVersionString"), i.findtext(SP + "version")) for i in items]

    def published(self, name, *versions):
        """A published feed holding these versions (dotted sparkle:version), signed with SIG2."""
        return self.file(name, MergeTests.feed(self, *[(v, wa.build_version(v), b64(SIG2)) for v in versions]))

    def test_writes_a_signed_item_that_verifies(self):
        # A beta with no published feed: the beta feed holds its item; there is no stable feed to rewrite.
        rc, setup, out = self.run_main(b64(SEED1), PUB1)
        self.assertEqual(rc, 0)
        items = ET.parse(self.beta).getroot().find("channel").findall("item")
        self.assertEqual(len(items), 1)
        enc = ET.parse(self.beta).getroot().find("channel/item/enclosure")
        self.assertEqual(enc.get("length"), str(os.path.getsize(setup)))
        self.assertTrue(wa.verify(PUB1, setup, base64.b64decode(enc.get(SP + "edSignature"))))
        self.assertFalse(os.path.exists(out), "a beta without a published stable feed wrote one")

    def test_a_stable_without_a_published_feed_starts_both_feeds_with_its_item(self):
        rc, setup, out = self.run_main(b64(SEED1), PUB1, version="2.90.0")
        self.assertEqual(rc, 0)
        self.assertEqual(self.shorts(out), [("2.90.0", "2.90.0.999")])
        self.assertEqual(self.shorts(self.beta), [("2.90.0", "2.90.0.999")])
        sig = ET.parse(out).getroot().find("channel/item/enclosure").get(SP + "edSignature")
        self.assertTrue(wa.verify(PUB1, setup, base64.b64decode(sig)))

    def test_canonical_merges_the_signed_item_into_the_published_feed(self):
        # Before #2613 the one published feed held betas too: the beta feed starts from it (no --beta-canonical), the
        # stable feed is rewritten from it without its beta and without the new beta.
        canonical = self.file("canonical-windows.xml", MergeTests.feed(
            self, ("2.89.0", "2089000999", b64(SIG2)), ("2.89.0-beta.2", "2.89.0.2", b64(SIG2))))
        rc, setup, out = self.run_main(b64(SEED1), PUB1, extra=["--canonical", canonical])
        self.assertEqual(rc, 0)
        self.assertEqual(self.shorts(self.beta),
                         [("2.90.0-beta.1", "2.90.0.1"), ("2.89.0", "2.89.0.999"), ("2.89.0-beta.2", "2.89.0.2")])
        items = ET.parse(self.beta).getroot().find("channel").findall("item")
        sig = items[0].find("enclosure").get(SP + "edSignature") if items else ""
        self.assertTrue(wa.verify(PUB1, setup, base64.b64decode(sig)))
        self.assertEqual(self.shorts(out), [("2.89.0", "2.89.0.999")])

    def test_a_beta_leaves_a_stable_feed_of_only_betas_empty(self):
        # The state a beta-only Windows history published before #2613: a stable install is offered nothing.
        canonical = self.published("canonical-windows.xml", "2.89.0-beta.3", "2.89.0-beta.2")
        rc, _, out = self.run_main(b64(SEED1), PUB1, extra=["--canonical", canonical])
        self.assertEqual(rc, 0)
        self.assertEqual(self.shorts(out), [])
        self.assertEqual([s for s, _ in self.shorts(self.beta)], ["2.90.0-beta.1", "2.89.0-beta.3", "2.89.0-beta.2"])

    def test_a_beta_merges_into_the_published_beta_feed(self):
        canonical = self.published("canonical-windows.xml", "2.89.0")
        beta = self.published("canonical-windows-beta.xml", "2.90.0-beta.1", "2.89.0")
        rc, _, out = self.run_main(b64(SEED1), PUB1, version="2.90.0-beta.2",
                                   extra=["--canonical", canonical, "--beta-canonical", beta])
        self.assertEqual(rc, 0)
        self.assertEqual([s for s, _ in self.shorts(self.beta)], ["2.90.0-beta.2", "2.90.0-beta.1", "2.89.0"])
        self.assertEqual([s for s, _ in self.shorts(out)], ["2.89.0"])

    def test_a_stable_joins_both_feeds_and_the_beta_feed_keeps_its_betas(self):
        canonical = self.published("canonical-windows.xml", "2.89.0")
        beta = self.published("canonical-windows-beta.xml", "2.90.0-beta.2", "2.90.0-beta.1", "2.89.0")
        rc, _, out = self.run_main(b64(SEED1), PUB1, version="2.90.0",
                                   extra=["--canonical", canonical, "--beta-canonical", beta])
        self.assertEqual(rc, 0)
        self.assertEqual([s for s, _ in self.shorts(out)], ["2.90.0", "2.89.0"])
        self.assertEqual([s for s, _ in self.shorts(self.beta)], ["2.90.0", "2.90.0-beta.2", "2.90.0-beta.1", "2.89.0"])

    def test_a_ci_package_is_a_pre_release(self):
        # The dry run's -ci.N: beta feed only, never into the stable feed.
        canonical = self.published("canonical-windows.xml", "2.89.0")
        rc, _, out = self.run_main(b64(SEED1), PUB1, version="2.90.0-ci.7", extra=["--canonical", canonical])
        self.assertEqual(rc, 0)
        self.assertEqual([s for s, _ in self.shorts(out)], ["2.89.0"])
        self.assertEqual([s for s, _ in self.shorts(self.beta)], ["2.90.0-ci.7", "2.89.0"])

    def test_a_canonical_feed_that_cannot_be_read_or_parsed_writes_nothing(self):
        # Either published feed, on a beta and on a stable run: neither feed is written.
        good = self.published("good.xml", "2.89.0")
        cases = [(option, version, name, data)
                 for option in ["--canonical", "--beta-canonical"] for version in ["2.90.0-beta.1", "2.90.0"]
                 for name, data in [("missing.xml", None), ("broken.xml", b"<rss><channel>")]]
        for option, version, name, data in cases:
            path = os.path.join(self.dir, name) if data is None else self.file(name, data)
            extra = [option, path] + (["--canonical", good] if option == "--beta-canonical" else [])
            with self.subTest(option=option, version=version, name=name), _Stderr() as err:
                rc, _, out = self.run_main(b64(SEED1), PUB1, version=version, extra=extra)
            self.assertEqual(rc, 1)
            self.assertFalse(os.path.exists(out))
            self.assertFalse(os.path.exists(self.beta))
            self.assertIn("windows_appcast: ", err.text)

    def test_a_key_that_is_not_the_pinned_key_writes_nothing(self):
        with _Stderr() as err:
            rc, _, out = self.run_main(b64(SEED2), PUB1)
        self.assertEqual(rc, 1)
        self.assertFalse(os.path.exists(out))
        self.assertFalse(os.path.exists(self.beta))
        self.assertIn("is not the key pair of SUPublicEDKey", err.text)

    def test_a_signature_that_fails_verification_writes_nothing(self):
        real = wa.verify
        wa.verify = lambda *a: False
        self.addCleanup(setattr, wa, "verify", real)
        with _Stderr() as err:
            rc, _, out = self.run_main(b64(SEED1), PUB1)
        self.assertEqual(rc, 1)
        self.assertFalse(os.path.exists(out))
        self.assertFalse(os.path.exists(self.beta))
        self.assertIn("does not verify against SUPublicEDKey", err.text)

    def run_public_key(self, secret, public_key, plist_pub=PUB2):
        setup = self.file("Prosper-Setup.exe", b"MZ fake installer bytes")
        out = os.path.join(self.dir, "appcast-windows.xml")
        os.environ["SPARKLE_PRIVATE_KEY"] = secret
        self.addCleanup(os.environ.pop, "SPARKLE_PRIVATE_KEY", None)
        rc = wa.main(["--installer", setup, "--version", "2.90.0-ci.7", "--url", URL, "--out", out,
                      "--beta-out", self.beta, "--plist", self.plist(plist_pub), "--public-key", public_key])
        return rc, setup, out

    def test_public_key_option_verifies_with_a_matching_key_and_ignores_the_plist(self):
        # The plist pins PUB2; the key pair given on the command line is SEED1/PUB1.
        rc, setup, out = self.run_public_key(b64(SEED1), b64(PUB1))
        self.assertEqual(rc, 0)
        enc = ET.parse(self.beta).getroot().find("channel/item/enclosure")
        self.assertTrue(wa.verify(PUB1, setup, base64.b64decode(enc.get(SP + "edSignature"))))

    def test_public_key_option_refuses_a_mismatched_key(self):
        with _Stderr() as err:
            rc, _, out = self.run_public_key(b64(SEED1), b64(PUB2), plist_pub=PUB1)
        self.assertEqual(rc, 1)
        self.assertFalse(os.path.exists(out))
        self.assertFalse(os.path.exists(self.beta))
        self.assertIn("is not the key pair of --public-key", err.text)

    def test_public_key_option_refuses_a_malformed_key(self):
        for bad in ["", "not base64!", b64(PUB1[:31])]:
            with self.subTest(bad=bad), _Stderr() as err:
                rc, _, out = self.run_public_key(b64(SEED1), bad, plist_pub=PUB1)
            self.assertEqual(rc, 1)
            self.assertFalse(os.path.exists(out))
            self.assertFalse(os.path.exists(self.beta))
            self.assertIn("--public-key is not a 32-byte base64", err.text)

    def test_public_key_option_failed_verification_writes_nothing(self):
        real = wa.verify
        wa.verify = lambda *a: False
        self.addCleanup(setattr, wa, "verify", real)
        with _Stderr() as err:
            rc, _, out = self.run_public_key(b64(SEED1), b64(PUB1))
        self.assertEqual(rc, 1)
        self.assertFalse(os.path.exists(out))
        self.assertFalse(os.path.exists(self.beta))
        self.assertIn("does not verify against --public-key", err.text)

    def test_a_bad_version_writes_nothing(self):
        with _Stderr():
            rc, _, out = self.run_main(b64(SEED1), PUB1, version="2.90.0-beta.999")
        self.assertEqual(rc, 1)
        self.assertFalse(os.path.exists(out))
        self.assertFalse(os.path.exists(self.beta))

    def test_the_repo_plist_pins_a_32_byte_key(self):
        self.assertEqual(len(wa.pinned_public_key(os.path.join(HERE, "Info.plist"))), 32)

    def test_a_plist_without_a_32_byte_key_is_refused(self):
        with self.assertRaisesRegex(wa.AppcastError, "no 32-byte base64 SUPublicEDKey"):
            wa.pinned_public_key(self.plist(PUB1[:31]))
        with self.assertRaisesRegex(wa.AppcastError, "no 32-byte base64 SUPublicEDKey"):
            wa.pinned_public_key(self.file("Empty.plist", plistlib.dumps({})))


class MergeTests(Base):
    """merge_feed: the new item folded into the published Windows feed, every item on the dotted sparkle:version."""

    def feed(self, *items):
        """A published feed of (shortVersionString or None, sparkle:version or None, signature) items, as an older
        windows_appcast.py wrote them."""
        rss = ET.Element("rss", {"version": "2.0"})
        channel = ET.SubElement(rss, "channel")
        ET.SubElement(channel, "title").text = "Prosper"
        for short, version, sig in items:
            item = ET.SubElement(channel, "item")
            if version is not None:
                ET.SubElement(item, SP + "version").text = version
            if short is not None:
                ET.SubElement(item, SP + "shortVersionString").text = short
            ET.SubElement(item, "enclosure", {"url": URL, SP + "os": "windows", SP + "edSignature": sig})
        return ET.tostring(rss, encoding="utf-8", xml_declaration=True)

    def merge(self, canonical, new_version="2.90.0-beta.1", sig=b64(SIG1)):
        lines = []
        out = wa.merge_feed(wa.appcast_xml(new_version, URL, 12345, sig), canonical, lines.append)
        items = ET.fromstring(out).find("channel").findall("item")
        return [(i.findtext(SP + "shortVersionString"), i.findtext(SP + "version"),
                 i.find("enclosure").get(SP + "edSignature")) for i in items], lines

    def test_merge_keeps_both_newest_first_with_the_windows_enclosure(self):
        canonical = wa.appcast_xml("2.89.0", URL.replace("2.90.0-beta.1", "2.89.0"), 1, b64(SIG2))
        items, lines = self.merge(canonical)
        self.assertEqual(items, [("2.90.0-beta.1", "2.90.0.1", b64(SIG1)), ("2.89.0", "2.89.0.999", b64(SIG2))])
        self.assertEqual(lines, [])
        out = ET.fromstring(wa.merge_feed(wa.appcast_xml("2.90.0-beta.1", URL, 12345, b64(SIG1)), canonical, print))
        self.assertEqual(out.find("channel/item/enclosure").get(SP + "os"), "windows")
        self.assertEqual(out.findtext("channel/title"), "Prosper")

    def test_an_old_integer_item_is_rewritten_from_its_short_version(self):
        # As the feed before QA q1612 held them: 2.89.0 would otherwise outrank the new 2.90.0-beta.1 under WinSparkle.
        canonical = self.feed(("2.89.0", "2089000999", b64(SIG2)), ("2.89.0-beta.2", "2089000002", b64(SIG2)))
        items, lines = self.merge(canonical)
        self.assertEqual([(s, v) for s, v, _ in items],
                         [("2.90.0-beta.1", "2.90.0.1"), ("2.89.0", "2.89.0.999"), ("2.89.0-beta.2", "2.89.0.2")])
        self.assertEqual(lines, ["rewrote the canonical item 2.89.0: sparkle:version '2089000999' -> 2.89.0.999",
                                 "rewrote the canonical item 2.89.0-beta.2: sparkle:version '2089000002' -> 2.89.0.2"])
        for _, version, _ in items:
            self.assertLessEqual(compare_versions(version, "2.90.0.1"), 0, version)

    def test_items_without_a_usable_short_version_or_a_version_are_dropped(self):
        canonical = self.feed((None, "2089000999", b64(SIG2)), ("garbage", "2.89.0.999", b64(SIG2)),
                              ("2.88.0", None, b64(SIG2)), ("2.87.0", "2.87.0.999", b64(SIG2)))
        items, lines = self.merge(canonical)
        self.assertEqual([(s, v) for s, v, _ in items], [("2.90.0-beta.1", "2.90.0.1"), ("2.87.0", "2.87.0.999")])
        self.assertEqual(lines, ["dropped a canonical item: no usable shortVersionString ('')",
                                 "dropped a canonical item: no usable shortVersionString ('garbage')",
                                 "dropped the canonical item 2.88.0: no sparkle:version"])

    def test_the_new_item_wins_a_tie(self):
        # The same version published before (a re-run), once as the old integer: the new signature is kept.
        canonical = self.feed(("2.90.0-beta.1", "2090000001", b64(SIG2)), ("2.89.0", "2.89.0.999", b64(SIG2)))
        items, _ = self.merge(canonical)
        self.assertEqual(items, [("2.90.0-beta.1", "2.90.0.1", b64(SIG1)), ("2.89.0", "2.89.0.999", b64(SIG2))])

    def test_the_newest_ten_are_kept_in_winsparkle_order(self):
        # 2.9.0 < 2.10.0 < 2.100.0 by number, not by text.
        olds = [f"2.{m}.0" for m in [9, 10, 100, 11, 12, 13, 14, 15, 16, 17, 18]]
        canonical = self.feed(*[(v, wa.build_version(v), b64(SIG2)) for v in olds])
        items, _ = self.merge(canonical, new_version="2.99.0-ci.5")
        self.assertEqual([s for s, _, _ in items], ["2.100.0", "2.99.0-ci.5", "2.18.0", "2.17.0", "2.16.0", "2.15.0",
                                                    "2.14.0", "2.13.0", "2.12.0", "2.11.0"])
        self.assertEqual(wa.KEEP, 10)

    def test_a_canonical_feed_that_is_not_an_appcast_is_an_error(self):
        new = wa.appcast_xml("2.90.0-beta.1", URL, 12345, b64(SIG1))
        with self.assertRaisesRegex(wa.AppcastError, "the canonical feed is not XML"):
            wa.merge_feed(new, b"<rss><channel>", print)
        with self.assertRaisesRegex(wa.AppcastError, "the canonical feed has no <channel>"):
            wa.merge_feed(new, b"<rss version='2.0'/>", print)
        with self.assertRaisesRegex(wa.AppcastError, "the new feed has no <channel>"):
            wa.merge_feed(b"<rss/>", wa.appcast_xml("2.89.0", URL, 1, b64(SIG2)), print)

    def stable(self, new_xml, canonical):
        lines = []
        out = wa.merge_feed(new_xml, canonical, lines.append, stable_only=True)
        items = ET.fromstring(out).find("channel").findall("item")
        return [i.findtext(SP + "shortVersionString") for i in items], lines

    def test_the_stable_feed_holds_no_pre_release_item(self):
        # #2613: WinSparkle ignores sparkle:channel, so a beta in the stable feed reaches every stable install. Left out
        # by its shortVersionString, channel tag or not (feed() writes none), the new item too.
        canonical = self.feed(*[(v, wa.build_version(v), b64(SIG2))
                                for v in ["2.90.0-beta.2", "2.89.0", "2.89.0-rc.1", "2.88.0-ci.4", "2.88.0"]])
        items, lines = self.stable(wa.appcast_xml("2.90.0-beta.3", URL, 1, b64(SIG1)), canonical)
        self.assertEqual(items, ["2.89.0", "2.88.0"])
        self.assertEqual(lines, [f"left the pre-release item {v} out of the stable feed"
                                 for v in ["2.90.0-beta.2", "2.89.0-rc.1", "2.88.0-ci.4", "2.90.0-beta.3"]])
        items, lines = self.stable(wa.appcast_xml("2.90.0", URL, 1, b64(SIG1)), canonical)
        self.assertEqual(items, ["2.90.0", "2.89.0", "2.88.0"])

    def test_the_stable_feed_without_a_new_item_or_without_a_canonical_feed(self):
        canonical = self.feed(("2.89.0", "2.89.0.999", b64(SIG2)), ("2.90.0-beta.1", "2.90.0.1", b64(SIG2)))
        self.assertEqual(self.stable(None, canonical), (["2.89.0"], [
            "left the pre-release item 2.90.0-beta.1 out of the stable feed"]))
        self.assertEqual(self.stable(wa.appcast_xml("2.90.0", URL, 1, b64(SIG1)), None), (["2.90.0"], []))
        # Without stable_only the merge keeps every item (the beta feed).
        lines = []
        out = wa.merge_feed(None, canonical, lines.append)
        self.assertEqual([i.findtext(SP + "shortVersionString") for i in ET.fromstring(out).find("channel")
                          .findall("item")], ["2.90.0-beta.1", "2.89.0"])
        self.assertEqual(lines, [])

    def test_a_pre_release_is_any_version_with_a_suffix(self):
        for version, expected in [("2.90.0", False), ("2.90.0-beta.1", True), ("2.90.0-rc.2", True),
                                  ("2.90.0-ci.7", True), ("9999.999.999", False)]:
            with self.subTest(version=version):
                self.assertEqual(wa.is_prerelease(version), expected)


class _Stderr:
    """Captures what main() prints to stderr."""

    def __enter__(self):
        import io
        self._saved, self._buf = sys.stderr, io.StringIO()
        sys.stderr = self._buf
        return self

    @property
    def text(self):
        return self._buf.getvalue()

    def __exit__(self, *exc):
        sys.stderr = self._saved


if __name__ == "__main__":
    unittest.main(verbosity=2)
