#!/usr/bin/env python3
"""Sign the Windows installer with Sparkle's EdDSA key and write a one-item appcast-windows.xml (#2581, W12).

Sparkle's sign_update is a macOS binary, so the Linux release job signs here instead, with the runner's OpenSSL 3
(Ed25519, `pkeyutl -rawin`): no pip install. Sparkle and WinSparkle sign and verify the whole file, no pre-hash.

The key is SPARKLE_PRIVATE_KEY, the same secret the Mac job uses: the base64 text Sparkle's `generate_keys -x` exports.
Accepted forms after base64 decoding:
  32 bytes  the Ed25519 seed (what Sparkle 2's generate_keys exports; the form assumed for this repo's secret);
  64 bytes  seed followed by its public key (NaCl/libsodium layout); the tail must be the seed's own public key.
The 96-byte legacy form (Sparkle 1's expanded private key plus public key) holds no seed and is refused with a message.

Before the appcast is written the signature is verified against SUPublicEDKey from scripts/Info.plist (the key the
apps pin); any mismatch exits non-zero and writes nothing.

--public-key B64 replaces that pinned key with the given 32-byte base64 public key, for the release job's dry run only:
the dry run signs with a throwaway key it generates itself (never SPARKLE_PRIVATE_KEY) and verifies against that key's
own public half. Releases never pass it. The plist is not read when it is given.

Usage:
    SPARKLE_PRIVATE_KEY=... windows_appcast.py --installer SETUP.exe --version 2.90.0-beta.1 \
        --url https://github.com/OWNER/REPO/releases/download/v2.90.0-beta.1/Prosper-Setup-2.90.0-beta.1.exe \
        --out appcast-windows.xml [--plist scripts/Info.plist | --public-key B64]

OPENSSL overrides the openssl binary (default: openssl on PATH).
"""
import argparse
import base64
import binascii
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET

SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", SPARKLE)

# DER prefixes of an Ed25519 PKCS#8 private key (RFC 8410) and of a SubjectPublicKeyInfo; the 32 key bytes follow.
PKCS8_PREFIX = bytes.fromhex("302e020100300506032b657004220420")
SPKI_PREFIX = bytes.fromhex("302a300506032b6570032100")

VERSION_RE = re.compile(r"^(\d{1,4})\.(\d{1,3})\.(\d{1,3})(?:-([0-9A-Za-z.-]+))?$")


class AppcastError(Exception):
    pass


def build_number(version):
    """The integer sparkle:version, bundle.sh's formula (bundle.sh:45-56): (MAJ*1e6 + MIN*1e3 + PAT)*1000 + PRE.

    PRE is 999 for a final release and the trailing number N of a pre-release ("-beta.N", 1..998), so betas sort
    below their final. A CI package ("-ci.N", the dry run's version) takes PRE 0, so it never sorts above a beta or a
    release of its base. Anything else is refused instead of guessed.
    """
    m = VERSION_RE.match(version or "")
    if not m:
        raise AppcastError(f"unusable version {version!r}: expected X.Y.Z or X.Y.Z-<pre>")
    major, minor, patch, pre = m.groups()  # VERSION_RE caps minor and patch at 999 (three digits)
    base = int(major) * 1000000 + int(minor) * 1000 + int(patch)
    if pre is None:
        return base * 1000 + 999
    if re.fullmatch(r"ci\.\d+", pre):
        return base * 1000
    tail = re.search(r"(\d+)$", pre)
    if not tail or len(tail.group(1)) > 3 or not 1 <= int(tail.group(1)) <= 998:
        raise AppcastError(f"{version!r}: a pre-release must end in a number from 1 to 998 (e.g. -beta.3)")
    return base * 1000 + int(tail.group(1))


def _openssl():
    return os.environ.get("OPENSSL") or shutil.which("openssl") or "openssl"


def _run(args):
    p = subprocess.run(args, capture_output=True)
    if p.returncode != 0:
        raise AppcastError(f"{os.path.basename(args[0])} {args[1]} exited {p.returncode}: "
                           f"{p.stderr.decode(errors='replace').strip()}")
    return p.stdout


def _pem(der, label):
    body = base64.encodebytes(der).decode().replace("\n", "")
    lines = [body[i:i + 64] for i in range(0, len(body), 64)]
    return f"-----BEGIN {label}-----\n" + "\n".join(lines) + f"\n-----END {label}-----\n"


class _Scratch:
    """A private temp folder (0700) removed on exit; the key file in it is 0600."""

    def __enter__(self):
        self.path = tempfile.mkdtemp(prefix="winappcast-")
        return self

    def write(self, name, data, mode=0o600):
        path = os.path.join(self.path, name)
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
        return path

    def __exit__(self, *exc):
        shutil.rmtree(self.path, ignore_errors=True)


def public_key_of(seed):
    with _Scratch() as s:
        key = s.write("key.pem", _pem(PKCS8_PREFIX + seed, "PRIVATE KEY").encode())
        der = _run([_openssl(), "pkey", "-in", key, "-pubout", "-outform", "DER"])
    if len(der) != len(SPKI_PREFIX) + 32 or not der.startswith(SPKI_PREFIX):
        raise AppcastError("openssl returned an unexpected public key encoding")
    return der[len(SPKI_PREFIX):]


def decode_seed(secret):
    """The 32-byte Ed25519 seed from the secret's base64 text (forms in the module doc)."""
    text = "".join((secret or "").split())
    if not text:
        raise AppcastError("SPARKLE_PRIVATE_KEY is empty")
    try:
        raw = base64.b64decode(text, validate=True)
    except (binascii.Error, ValueError):
        raise AppcastError("SPARKLE_PRIVATE_KEY is not base64") from None
    if len(raw) == 32:
        return raw
    if len(raw) == 64:
        seed, pub = raw[:32], raw[32:]
        if public_key_of(seed) != pub:
            raise AppcastError("SPARKLE_PRIVATE_KEY is 64 bytes but its second half is not the first half's "
                               "public key (not the seed-plus-public-key form)")
        return seed
    if len(raw) == 96:
        raise AppcastError("SPARKLE_PRIVATE_KEY is the 96-byte legacy Sparkle 1 form (expanded private key), which "
                           "holds no seed; re-export it with Sparkle 2's generate_keys -x")
    raise AppcastError(f"SPARKLE_PRIVATE_KEY decodes to {len(raw)} bytes; expected 32 (seed) or 64 (seed + public key)")


def sign(seed, path):
    with _Scratch() as s:
        key = s.write("key.pem", _pem(PKCS8_PREFIX + seed, "PRIVATE KEY").encode())
        sig = _run([_openssl(), "pkeyutl", "-sign", "-rawin", "-inkey", key, "-in", path])
    if len(sig) != 64:
        raise AppcastError(f"openssl wrote a {len(sig)}-byte signature, expected 64")
    return sig


def verify(public_key, path, signature):
    """True when `signature` is a valid Ed25519 signature of the file at `path` under `public_key` (32 bytes).

    A signature or key of the wrong length is refused by openssl itself (exit 1), so it is False too.
    """
    with _Scratch() as s:
        pub = s.write("pub.pem", _pem(SPKI_PREFIX + public_key, "PUBLIC KEY").encode(), 0o644)
        sig = s.write("sig.bin", signature, 0o644)
        p = subprocess.run([_openssl(), "pkeyutl", "-verify", "-rawin", "-pubin", "-inkey", pub,
                            "-in", path, "-sigfile", sig], capture_output=True)
    return p.returncode == 0


def pinned_public_key(plist_path):
    with open(plist_path, "rb") as fh:
        text = plistlib.load(fh).get("SUPublicEDKey")
    try:
        key = base64.b64decode(text or "", validate=True)
    except (binascii.Error, ValueError):
        key = b""
    if len(key) != 32:
        raise AppcastError(f"{plist_path} carries no 32-byte base64 SUPublicEDKey")
    return key


def decode_public_key(text):
    """The 32-byte key from --public-key's base64 text."""
    try:
        key = base64.b64decode("".join((text or "").split()), validate=True)
    except (binascii.Error, ValueError):
        key = b""
    if len(key) != 32:
        raise AppcastError("--public-key is not a 32-byte base64 Ed25519 public key")
    return key


def appcast_xml(version, url, length, signature_b64):
    """A one-item feed. A pre-release (any '-' suffix, release.yml's rule) is on the beta channel, as on the Mac."""
    rss = ET.Element("rss", {"version": "2.0"})
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "Prosper"
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = version
    ET.SubElement(item, f"{{{SPARKLE}}}version").text = str(build_number(version))
    ET.SubElement(item, f"{{{SPARKLE}}}shortVersionString").text = version
    if "-" in version:
        ET.SubElement(item, f"{{{SPARKLE}}}channel").text = "beta"
    ET.SubElement(item, "enclosure", {
        "url": url,
        "length": str(length),
        "type": "application/octet-stream",
        f"{{{SPARKLE}}}os": "windows",
        f"{{{SPARKLE}}}edSignature": signature_b64,
    })
    return ET.tostring(rss, encoding="utf-8", xml_declaration=True)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--installer", required=True)
    ap.add_argument("--version", required=True)
    ap.add_argument("--url", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--plist", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "Info.plist"))
    ap.add_argument("--public-key", help="dry run only: verify against this base64 public key, not SUPublicEDKey")
    args = ap.parse_args(argv)
    try:
        build = build_number(args.version)
        if args.public_key is not None:
            pinned, what = decode_public_key(args.public_key), "--public-key"
        else:
            pinned, what = pinned_public_key(args.plist), "SUPublicEDKey"
        seed = decode_seed(os.environ.get("SPARKLE_PRIVATE_KEY", ""))
        if public_key_of(seed) != pinned:
            raise AppcastError("SPARKLE_PRIVATE_KEY is not the key pair of " + (
                "--public-key" if what == "--public-key" else "SUPublicEDKey in " + args.plist))
        signature = sign(seed, args.installer)
        if not verify(pinned, args.installer, signature):
            raise AppcastError("the installer's signature does not verify against " + what)
        data = appcast_xml(args.version, args.url, os.path.getsize(args.installer),
                           base64.b64encode(signature).decode())
    except (AppcastError, OSError) as e:
        print(f"windows_appcast: {e}", file=sys.stderr)
        return 1
    with open(args.out, "wb") as fh:
        fh.write(data)
    print(f"wrote {args.out}: {args.version} (build {build}), signature verified against {what}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
