#!/usr/bin/env python3
"""released_builds.py - checks that released-builds.txt lists the plug-ins of every release.

    decode/loader/released_builds.py

A release is a tag v<number> whose ReleaseAssets/GPU-Package.zip holds plug-in bundles. Their
hashes are read out of the package, nothing is unpacked or run. What is missing is printed as
the lines to add. Exit status: 0 all are listed, 1 some are missing, 2 this copy of the
repository has no such tag (a shallow clone).
"""
import hashlib
import io
import os
import plistlib
import re
import struct
import subprocess
import sys
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
PACKAGE = "ReleaseAssets/GPU-Package.zip"
HASHES = {1: hashlib.sha1, 2: hashlib.sha256}  # CS_HASHTYPE_*


def git(*args):
    r = subprocess.run(["git", "-C", HERE, *args], capture_output=True)
    return r.stdout if r.returncode == 0 else None


def cdhash(d):
    """What `codesign -dvvv` prints as CDHash for a plug-in's x86_64 code."""
    if struct.unpack_from(">I", d)[0] == 0xCAFEBABE:
        for i in range(struct.unpack_from(">I", d, 4)[0]):
            cpu, _, at, size, _ = struct.unpack_from(">5I", d, 8 + 20 * i)
            if cpu == 0x01000007:
                d = d[at : at + size]
                break
    at, best = 32, (0, None)
    for _ in range(struct.unpack_from("<I", d, 16)[0]):
        cmd, size = struct.unpack_from("<II", d, at)
        if cmd == 0x1D:  # LC_CODE_SIGNATURE
            blob = struct.unpack_from("<I", d, at + 8)[0]
            for i in range(struct.unpack_from(">I", d, blob + 8)[0]):
                slot, off = struct.unpack_from(">II", d, blob + 12 + 8 * i)
                if slot != 0 and not 0x1000 <= slot < 0x1005:
                    continue  # not a code directory
                cd = blob + off
                length = struct.unpack_from(">I", d, cd + 4)[0]
                kind = d[cd + 37]
                if kind in HASHES and kind > best[0]:
                    best = (kind, HASHES[kind](d[cd : cd + length]).hexdigest()[:40])
        at += size
    return best[1]


def bundles(package):
    z = zipfile.ZipFile(io.BytesIO(package))
    for name in sorted(z.namelist()):
        m = re.fullmatch(r"(?:.*/)?decode/build/(\w+)\.bundle/Contents/Info\.plist", name)
        if m:
            info = plistlib.loads(z.read(name))
            exe = name[: -len("Info.plist")] + "MacOS/" + info["CFBundleExecutable"]
            yield m[1], info["CFBundleShortVersionString"], cdhash(z.read(exe))


def main():
    listed = set()
    with open(os.path.join(HERE, "released-builds.txt")) as f:
        for line in f:
            m = re.match(r"(?:# *)?([0-9a-f]{40}) ", line)  # with a #: refused on purpose
            if m:
                listed.add(m[1])
    read, missing, releases = {}, {}, 0
    tags = (git("tag", "--list", "v[0-9]*", "--sort=version:refname") or b"").decode().split()
    for tag in tags:
        blob = git("rev-parse", "-q", "--verify", f"{tag}:{PACKAGE}")
        if blob is None:
            continue
        releases += 1
        blob = blob.decode().strip()
        if blob not in read:
            read[blob] = list(bundles(git("cat-file", "blob", blob)))
        for name, version, h in read[blob]:
            if h not in listed:
                missing.setdefault(h, (name, version, []))[2].append(tag[1:])
    if releases == 0:
        print("no release tag with a GPU package here")
        return 2
    for h, (name, version, tags) in missing.items():
        span = tags[0] if len(tags) == 1 else f"{tags[0]} to {tags[-1]}"
        print(f"{h} {name} {version} RyzenStatus {span}")
    if missing:
        print(f"{len(missing)} plug-in builds of published releases are not in released-builds.txt")
        return 1
    print(f"the plug-ins of all {releases} releases are listed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
