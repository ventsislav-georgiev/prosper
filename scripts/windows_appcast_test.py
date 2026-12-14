#!/usr/bin/env python3
"""Self-test for windows_appcast.py (#2581): python3 -I -B scripts/windows_appcast_test.py

Signs with the public RFC 8032 section 7.1 test keys only (never a real key), in a throwaway temp folder. Needs an
OpenSSL 3 on PATH (or $OPENSSL), as the release job's ubuntu-latest runner has; nothing is skipped without it.
"""

import base64
import os
import plistlib
import shutil
import subprocess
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


class BuildNumberTests(unittest.TestCase):
    def test_matches_bundle_sh(self):
        # The examples in bundle.sh's comment.
        self.assertEqual(wa.build_number("2.55.0-beta.1"), 2055000001)
        self.assertEqual(wa.build_number("2.55.0-beta.2"), 2055000002)
        self.assertEqual(wa.build_number("2.55.0"), 2055000999)
        self.assertEqual(wa.build_number("2.54.0"), 2054000999)

    def test_ci_package_sorts_below_every_beta_and_release_of_its_base(self):
        self.assertEqual(wa.build_number("2.90.0-ci.1234"), 2090000000)
        self.assertLess(wa.build_number("2.90.0-ci.1234"), wa.build_number("2.90.0-beta.1"))

    def test_unusable_versions_are_refused(self):
        for bad in ["v2.90.0", "2.90", "", "2.90.0-beta.999", "2.90.0-beta.0", "2.90.0-rc", "2.1000.0", "2.1.1000",
                    "2.90.0-beta.0001"]:
            with self.subTest(bad=bad), self.assertRaises(wa.AppcastError):
                wa.build_number(bad)


class AppcastXmlTests(unittest.TestCase):
    def item(self, version):
        root = ET.fromstring(wa.appcast_xml(version, URL, 12345, b64(SIG1)))
        items = root.find("channel").findall("item")
        self.assertEqual(len(items), 1)
        return items[0]

    def test_beta_item(self):
        item = self.item("2.90.0-beta.1")
        self.assertEqual(item.findtext(SP + "version"), "2090000001")
        self.assertEqual(item.findtext(SP + "shortVersionString"), "2.90.0-beta.1")
        self.assertEqual(item.findtext(SP + "channel"), "beta")
        enc = item.find("enclosure")
        self.assertEqual(enc.get("url"), URL)
        self.assertEqual(enc.get("length"), "12345")
        self.assertEqual(enc.get(SP + "os"), "windows")
        self.assertEqual(enc.get(SP + "edSignature"), b64(SIG1))

    def test_stable_item_has_no_channel(self):
        item = self.item("2.90.0")
        self.assertEqual(item.findtext(SP + "version"), "2090000999")
        self.assertTrue(item.find(SP + "channel") is None)


class MainTests(Base):
    def run_main(self, secret, pub, version="2.90.0-beta.1"):
        setup = self.file("Prosper-Setup.exe", b"MZ fake installer bytes")
        out = os.path.join(self.dir, "appcast-windows.xml")
        os.environ["SPARKLE_PRIVATE_KEY"] = secret
        self.addCleanup(os.environ.pop, "SPARKLE_PRIVATE_KEY", None)
        rc = wa.main(["--installer", setup, "--version", version, "--url", URL, "--out", out,
                      "--plist", self.plist(pub)])
        return rc, setup, out

    def test_writes_a_signed_item_that_verifies(self):
        rc, setup, out = self.run_main(b64(SEED1), PUB1)
        self.assertEqual(rc, 0)
        enc = ET.parse(out).getroot().find("channel/item/enclosure")
        self.assertEqual(enc.get("length"), str(os.path.getsize(setup)))
        self.assertTrue(wa.verify(PUB1, setup, base64.b64decode(enc.get(SP + "edSignature"))))

    def test_a_key_that_is_not_the_pinned_key_writes_nothing(self):
        with _Stderr() as err:
            rc, _, out = self.run_main(b64(SEED2), PUB1)
        self.assertEqual(rc, 1)
        self.assertFalse(os.path.exists(out))
        self.assertIn("is not the key pair of SUPublicEDKey", err.text)

    def test_a_signature_that_fails_verification_writes_nothing(self):
        real = wa.verify
        wa.verify = lambda *a: False
        self.addCleanup(setattr, wa, "verify", real)
        with _Stderr() as err:
            rc, _, out = self.run_main(b64(SEED1), PUB1)
        self.assertEqual(rc, 1)
        self.assertFalse(os.path.exists(out))
        self.assertIn("does not verify against SUPublicEDKey", err.text)

    def run_public_key(self, secret, public_key, plist_pub=PUB2):
        setup = self.file("Prosper-Setup.exe", b"MZ fake installer bytes")
        out = os.path.join(self.dir, "appcast-windows.xml")
        os.environ["SPARKLE_PRIVATE_KEY"] = secret
        self.addCleanup(os.environ.pop, "SPARKLE_PRIVATE_KEY", None)
        rc = wa.main(["--installer", setup, "--version", "2.90.0-ci.7", "--url", URL, "--out", out,
                      "--plist", self.plist(plist_pub), "--public-key", public_key])
        return rc, setup, out

    def test_public_key_option_verifies_with_a_matching_key_and_ignores_the_plist(self):
        # The plist pins PUB2; the key pair given on the command line is SEED1/PUB1.
        rc, setup, out = self.run_public_key(b64(SEED1), b64(PUB1))
        self.assertEqual(rc, 0)
        enc = ET.parse(out).getroot().find("channel/item/enclosure")
        self.assertTrue(wa.verify(PUB1, setup, base64.b64decode(enc.get(SP + "edSignature"))))

    def test_public_key_option_refuses_a_mismatched_key(self):
        with _Stderr() as err:
            rc, _, out = self.run_public_key(b64(SEED1), b64(PUB2), plist_pub=PUB1)
        self.assertEqual(rc, 1)
        self.assertFalse(os.path.exists(out))
        self.assertIn("is not the key pair of --public-key", err.text)

    def test_public_key_option_refuses_a_malformed_key(self):
        for bad in ["", "not base64!", b64(PUB1[:31])]:
            with self.subTest(bad=bad), _Stderr() as err:
                rc, _, out = self.run_public_key(b64(SEED1), bad, plist_pub=PUB1)
            self.assertEqual(rc, 1)
            self.assertFalse(os.path.exists(out))
            self.assertIn("--public-key is not a 32-byte base64", err.text)

    def test_public_key_option_failed_verification_writes_nothing(self):
        real = wa.verify
        wa.verify = lambda *a: False
        self.addCleanup(setattr, wa, "verify", real)
        with _Stderr() as err:
            rc, _, out = self.run_public_key(b64(SEED1), b64(PUB1))
        self.assertEqual(rc, 1)
        self.assertFalse(os.path.exists(out))
        self.assertIn("does not verify against --public-key", err.text)

    def test_a_bad_version_writes_nothing(self):
        with _Stderr():
            rc, _, out = self.run_main(b64(SEED1), PUB1, version="2.90.0-beta.999")
        self.assertEqual(rc, 1)
        self.assertFalse(os.path.exists(out))

    def test_the_repo_plist_pins_a_32_byte_key(self):
        self.assertEqual(len(wa.pinned_public_key(os.path.join(HERE, "Info.plist"))), 32)

    def test_a_plist_without_a_32_byte_key_is_refused(self):
        with self.assertRaisesRegex(wa.AppcastError, "no 32-byte base64 SUPublicEDKey"):
            wa.pinned_public_key(self.plist(PUB1[:31]))
        with self.assertRaisesRegex(wa.AppcastError, "no 32-byte base64 SUPublicEDKey"):
            wa.pinned_public_key(self.file("Empty.plist", plistlib.dumps({})))


class MergeTests(Base):
    """merge_appcast.py, unchanged, keeps the Windows item whole and orders it by its integer sparkle:version."""

    def test_merge_keeps_the_windows_enclosure(self):
        old = self.file("canonical.xml", wa.appcast_xml("2.89.0", URL.replace("2.90.0-beta.1", "2.89.0"), 1, b64(SIG2)))
        new = self.file("new.xml", wa.appcast_xml("2.90.0-beta.1", URL, 12345, b64(SIG1)))
        out = os.path.join(self.dir, "out.xml")
        subprocess.run([sys.executable, "-I", "-B", os.path.join(HERE, "merge_appcast.py"), old, new, out],
                       check=True, capture_output=True)
        items = ET.parse(out).getroot().find("channel").findall("item")
        self.assertEqual([i.findtext(SP + "shortVersionString") for i in items], ["2.90.0-beta.1", "2.89.0"])
        enc = items[0].find("enclosure")
        self.assertEqual(enc.get(SP + "os"), "windows")
        self.assertEqual(enc.get(SP + "edSignature"), b64(SIG1))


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
