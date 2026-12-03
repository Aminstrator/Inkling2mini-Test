#!/usr/bin/env bash
# package.sh — build the stageable deployment tarball + checksums.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STAMP="$(date +%Y%m%d)"
OUT="$HERE/../ciru-deploy-package-${STAMP}.tar.gz"
# shellcheck disable=SC2046
tar -czf "$OUT" -C "$HERE" $(ls -A "$HERE" | grep -v '^ciru-deploy-package-')
cp "$OUT" /tmp/ciru-deploy-package.tar.gz   # canonical name for cloud-drive upload
echo "package: $OUT ($(du -h "$OUT" | cut -f1))"
echo "canonical copy for upload: /tmp/ciru-deploy-package.tar.gz"
sha256sum "$OUT" "$HERE/../ciru-deploy-package-${STAMP}.tar.gz" 2>/dev/null || true
