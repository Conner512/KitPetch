#!/usr/bin/env python3
"""Read-only integrity check for KitPetch's pinned local identity, not a macOS trust decision."""
import hashlib
import os
import plistlib
import ssl
import stat
import struct
import subprocess
import sys
from contextlib import ExitStack
from pathlib import Path


IDENTIFIER = "com.conner.kitpetch"
OPENSSL = "/opt/homebrew/opt/openssl@3/bin/openssl"
# Official Sparkle 2.11.0 universal macOS framework, copied without re-signing.
# Recompute these pins from a verified upstream SDK when upgrading Sparkle.
SPARKLE = "Frameworks/Sparkle.framework"
SPARKLE_DIGEST = "c235d2d2ec358aa1d1f52ecd41e0fb78f605cd63f9c97603b81aa7a0c6e098f6"
SPARKLE_CDHASHES = ("96957138b69525c24ddad299de8ef2b7a56e61cf", "db1a47f6a95f82c00bb8937ecd29da96826206b0")
SPARKLE_LICENSE = "Resources/Sparkle-LICENSE.txt"
SPARKLE_LICENSE_DIGEST = "389a4e4e9a32f059775b13a06e25a591445ba229d2838d26dd3e7c0c45127cfe"


def require(ok, message):
    if not ok:
        raise ValueError(message)


def openssl(data, *args, fds=()):
    result = subprocess.run([OPENSSL, *args], input=data, capture_output=True,
                            env={"LC_ALL": "C", "OPENSSL_CONF": "/dev/null"}, pass_fds=fds)
    require(result.returncode == 0, result.stderr.decode(errors="replace").strip())
    return result.stdout


def verify_cms(cms, directory, cert):
    """Only the explicitly supplied non-CA code-signing leaf can sign this detached CMS."""
    pem = ssl.DER_cert_to_PEM_cert(cert).encode("ascii")
    embedded = openssl(cms, "pkcs7", "-inform", "DER", "-print_certs", "-quiet")
    require(embedded.strip() == pem.strip(), "CMS certificate differs from the pinned certificate")
    require(openssl(cms, "cms", "-cmsout", "-inform", "DER", "-outform", "DER") == cms,
            "noncanonical CMS or trailing bytes")
    description = openssl(cms, "cms", "-cmsout", "-inform", "DER", "-print")
    require(b"eContent: <ABSENT>" in description and b"eContentType: pkcs7-data " in description
            and description.count(b"digestAlgorithm:") == 1
            and b"digestAlgorithm: \n          algorithm: sha256 " in description
            and b"unsignedAttrs:\n          <ABSENT>" in description, "unexpected CMS profile")
    profile = openssl(cert, "x509", "-inform", "DER", "-noout", "-text")
    require(b"CA:FALSE" in profile and b"Digital Signature\n" in profile
            and b"Extended Key Usage: critical\n                Code Signing\n" in profile,
            "expected a dedicated code-signing leaf")

    # No filesystem writes. Small immutable inputs go over separate pipes. stdin
    # carries the (potentially larger) actual CodeDirectory, never embedded content.
    with ExitStack() as stack:
        fds = []
        for value in (cms, pem, pem):
            require(len(value) < 8192, "oversized local signature")
            reader, writer = os.pipe()
            stack.callback(os.close, reader)
            with os.fdopen(writer, "wb") as output:
                output.write(value)
            fds.append(reader)
        signed, signer, anchor = ("/dev/fd/%d" % fd for fd in fds)
        # OpenSSL has no Code Signing purpose preset. Check EKU above, then
        # validate the pinned leaf, validity dates, CMS attributes and signature.
        verified = openssl(directory, "cms", "-verify", "-binary", "-inform", "DER",
                           "-in", signed, "-content", "/dev/stdin", "-nointern",
                           "-certfile", signer, "-CAfile", anchor, "-no-CApath", "-no-CAstore",
                           "-purpose", "any", "-partial_chain", "-check_ss_sig", fds=fds)
        require(verified == directory, "CMS does not sign this CodeDirectory")


def signature(image):
    magic, cpu, _, kind, count, size = struct.unpack_from("<6I", image)
    require((magic, cpu, kind) == (0xFEEDFACF, 0x0100000C, 2), "not a thin arm64 executable")
    offset, signatures = 32, []
    for _ in range(count):
        command, length = struct.unpack_from("<II", image, offset)
        require(length >= 8 and length % 8 == 0, "invalid Mach-O command")
        if command == 0x1D:  # LC_CODE_SIGNATURE
            require(length == 16, "invalid LC_CODE_SIGNATURE")
            signatures.append(struct.unpack_from("<II", image, offset + 8))
        offset += length
    (start, length), = signatures
    require(offset == 32 + size <= start and start + length == len(image), "invalid signature bounds")
    blob = image[start:]
    magic, used, count = struct.unpack_from(">3I", blob)
    require(magic == 0xFADE0CC0 and count == 3 and used <= length and not any(blob[used:]),
            "invalid signature superblob or padding")
    cursor, entries = 12 + 8 * count, []
    for i, expected in enumerate([(0, 0xFADE0C02), (2, 0xFADE0C01), (0x10000, 0xFADE0B01)]):
        slot, pos = struct.unpack_from(">II", blob, 12 + i * 8)
        tag, n = struct.unpack_from(">II", blob, pos)
        require((slot, tag) == expected and pos == cursor and 8 <= n <= used - pos,
                "invalid signature slot")
        cursor += n
        entries.append(blob[pos:cursor])
    require(cursor == used, "unaccounted signature data")
    return image[:start], *entries


def framework_digest(framework, paths):
    """Hash the unmodified Sparkle SDK tree, never dereferencing its symlinks."""
    digest = hashlib.sha256()
    for item in sorted(paths, key=lambda p: p.relative_to(framework).as_posix()):
        mode = item.lstat().st_mode
        if stat.S_ISLNK(mode):
            target = os.readlink(item)
            require(not os.path.isabs(target) and ".." not in Path(target).parts,
                    "unsafe Sparkle symlink")
            kind, data = b"L", os.fsencode(target)
        elif stat.S_ISREG(mode):
            kind, data = b"F" + bytes([mode & 0o111]), item.read_bytes()
        else:
            require(stat.S_ISDIR(mode), "unexpected special file in Sparkle")
            kind, data = b"D", b""
        digest.update(item.relative_to(framework).as_posix().encode("utf-8") + b"\0")
        digest.update(kind + hashlib.sha256(data).digest())
    return digest.hexdigest()


def verify(app, certificate):
    root = app / "Contents"
    require(not app.is_symlink() and not certificate.is_symlink(), "unexpected symlink")
    cert = certificate.read_bytes()
    paths = list(app.rglob("*"))
    framework = root / SPARKLE
    nested = {p for p in paths if framework in p.parents}
    outer = set(paths) - nested
    require(all(not p.is_symlink() and (p.is_file() or p.is_dir()) for p in outer),
            "unexpected link or special file in bundle")
    if framework in outer:
        require(framework.is_dir() and framework_digest(framework, nested) == SPARKLE_DIGEST,
                "Sparkle.framework differs from the pinned SDK")
    info = (root / "Info.plist").read_bytes()
    resources = (root / "_CodeSignature/CodeResources").read_bytes()
    code, cd, dr, wrapper = signature((root / "MacOS/KitPetch").read_bytes())
    verify_cms(wrapper[8:], cd, cert)

    # This signing profile has exactly three special slots and one SHA-256
    # slot for each 16 KiB page, including the final unpadded fragment.
    version, flags, hashes, ident, special, pages, limit, width, algorithm, platform, shift = (
        struct.unpack_from(">7I4B", cd, 8))
    require((version, flags, ident, special, width, algorithm, platform, shift) ==
            (0x20400, 0, 88, 3, 32, 2, 0, 14), "unsupported CodeDirectory profile")
    page = 1 << shift
    require(limit == len(code) and pages == (limit + page - 1) // page
            and hashes + width * pages == len(cd) and not any(cd[40:64]), "invalid signing bounds")
    require(cd[ident:hashes - width * special] == IDENTIFIER.encode() + b"\0", "wrong code identifier")
    for index, data in [(-3, resources), (-2, dr), (-1, info)]:
        pos = hashes + index * width
        require(cd[pos:pos + width] == hashlib.sha256(data).digest(), "invalid special slot %d" % index)
    for index in range(pages):
        pos = hashes + index * width
        data = code[index * page:(index + 1) * page]
        require(cd[pos:pos + width] == hashlib.sha256(data).digest(), "invalid code page %d" % index)

    # Exact binary DR: identifier AND certificate leaf = H"<SHA-1 of DER>".
    # SHA-1 is part of Apple's requirement encoding. The CMS pin above uses full DER.
    expected = struct.pack(">11I", 0xFADE0C01, 96, 1, 3, 20, 0xFADE0C00, 76, 1, 6, 2, 19)
    expected += IDENTIFIER.encode() + b"\0" + struct.pack(">3I", 4, 0, 20) + hashlib.sha1(cert).digest()
    require(dr == expected, "unexpected designated requirement")
    metadata = plistlib.loads(info)
    require(metadata["CFBundleIdentifier"] == IDENTIFIER and metadata["CFBundleExecutable"] == "KitPetch"
            and metadata["CFBundlePackageType"] == "APPL", "unexpected bundle identity")
    manifest = plistlib.loads(resources)
    names = {p.relative_to(root).as_posix() for p in outer if p.is_file()}
    names -= {"Info.plist", "MacOS/KitPetch", "_CodeSignature/CodeResources"}
    # Modern resource seals represent nested code by its designated requirement.
    # Legacy seals include only the top-level resources.
    if framework in outer:
        arm, intel = SPARKLE_CDHASHES
        require(manifest["files2"].get(SPARKLE) == {
            "cdhash": bytes.fromhex(arm), "requirement": f'cdhash H"{arm}" or cdhash H"{intel}"'
        }, "invalid Sparkle code seal")
        require(SPARKLE_LICENSE in names
                and hashlib.sha256((root / SPARKLE_LICENSE).read_bytes()).hexdigest() == SPARKLE_LICENSE_DIGEST,
                "missing or altered Sparkle license")
    expected_modern = names | ({SPARKLE} if framework in outer else set())
    require(set(manifest["files"]) == names and set(manifest["files2"]) == expected_modern
            and "Resources/KitPetch.icns" in names, "unsealed or missing resources")
    for name in names:
        require(name.startswith("Resources/"), "unexpected bundle file")
        data = (root / name).read_bytes()
        legacy = hashlib.sha1(data).digest()
        modern = {"hash2": hashlib.sha256(data).digest()}
        # macOS marks localized files as optional in both resource seals.
        # Still require every signed file to be present and match both hashes.
        if Path(name).parent.suffix == ".lproj":
            legacy = {"hash": legacy, "optional": True}
            modern["optional"] = True
        require(manifest["files"][name] == legacy and manifest["files2"][name] == modern,
                "resource hash mismatch: " + name)
    return pages, len(names)


if __name__ == "__main__":
    try:
        _, bundle, pin = sys.argv
        pages, resources = verify(Path(bundle), Path(pin))
    except Exception as error:
        sys.exit("KitPetch offline integrity check failed: %s" % error)
    print("KitPetch offline integrity OK (pinned CMS, DR, %d pages, %d resources). "
          "macOS trust and privacy grants are not evaluated." % (pages, resources))
