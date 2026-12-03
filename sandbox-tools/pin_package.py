#!/usr/bin/env python3
"""
pin_package.py — compute the pinned-package constants for ecohash_init.sh.

After pushing a commit of this repository, run:

    python3 sandbox-tools/pin_package.py <COMMIT_SHA>

It downloads the codeload archive for that commit (exactly what
ecohash_init.sh fetches), computes its SHA-256, and prints the two constants
to paste into ecohash_init.sh (PKG_COMMIT / PKG_SHA256) — or with --write,
updates them in place. Updating the package later = new commit + re-run this
tool + second commit (bootstrap is self-referential, so the pin points at the
previous commit; see DEPLOYMENT_NOTES.md §8).
"""
import hashlib
import re
import subprocess
import sys
import urllib.request

REPO = "Aminstrator/Inkling2mini-Test"


def fetch_len_and_hash(sha: str):
    url = f"https://codeload.github.com/{REPO}/tar.gz/{sha}"
    h = hashlib.sha256()
    total = 0
    req = urllib.request.Request(url, headers={"User-Agent": "ciru-deploy-pin/1.0"})
    with urllib.request.urlopen(req, timeout=120) as r:
        while True:
            chunk = r.read(1 << 20)
            if not chunk:
                break
            h.update(chunk)
            total += len(chunk)
    return h.hexdigest(), total


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        sys.exit(2)
    sha = sys.argv[1].strip()
    write = "--write" in sys.argv
    digest, size = fetch_len_and_hash(sha)
    print(f"archive: https://codeload.github.com/{REPO}/tar.gz/{sha}")
    print(f"size:    {size} bytes")
    print(f"sha256:  {digest}")
    print()
    print("Constants for ecohash_init.sh:")
    print(f'PKG_COMMIT="{sha}"')
    print(f'PKG_SHA256="{digest}"')
    if write:
        path = "ecohash_init.sh"
        src = open(path).read()
        src = re.sub(r'PKG_COMMIT="\$\{PKG_COMMIT:-[^}]*\}"', f'PKG_COMMIT="${{PKG_COMMIT:-{sha}}}"', src)
        src = re.sub(r'PKG_SHA256="\$\{PKG_SHA256:-[^}]*\}"', f'PKG_SHA256="${{PKG_SHA256:-{digest}}}"', src)
        open(path, "w").write(src)
        print(f"\nupdated {path} in place")
    # also verify the placeholders in ciru_env.sh for consistency
    try:
        env = open("config/ciru_env.sh").read()
        m1 = re.search(r'PKG_COMMIT="\$\{PKG_COMMIT:-([^}]*)\}"', env)
        m2 = re.search(r'PKG_SHA256="\$\{PKG_SHA256:-([^}]*)\}"', env)
        print(f"ciru_env.sh currently pins: PKG_COMMIT={m1.group(1) if m1 else '?'} PKG_SHA256={m2.group(1) if m2 else '?'}")
    except FileNotFoundError:
        pass


if __name__ == "__main__":
    main()
