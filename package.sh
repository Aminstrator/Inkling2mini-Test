#!/usr/bin/env bash
# package.sh — build the stageable deployment tarball + checksums.
# The tarball layout matches what ecohash_init.sh expects (top-level files +
# config/ + bundle/ + docker/ + reference/ + sandbox-tools/ + .github/).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STAMP="$(date +%Y%m%d)"
OUT="$HERE/../ciru-deploy-package-${STAMP}.tar.gz"
# shellcheck disable=SC2046
tar -czf "$OUT" -C "$HERE" $(ls -A "$HERE" | grep -v '^ciru-deploy-package-')
cp "$OUT" /tmp/ciru-deploy-package.tar.gz   # canonical name for cloud-drive upload
echo "package: $OUT ($(du -h "$OUT" | cut -f1))"
echo "canonical copy for upload: /tmp/ciru-deploy-package.tar.gz"
echo "SHA-256 (record this; it is the PKG_FALLBACK_SHA256 for manual uploads):"
sha256sum "$OUT"
