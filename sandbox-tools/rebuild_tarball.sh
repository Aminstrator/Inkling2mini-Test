#!/usr/bin/env bash
# rebuild_tarball.sh — rebuild ciru-deploy-package tarball from the package dir
set -euo pipefail
cd /home/z/my-project/download
rm -f ciru-deploy-package-20261203.tar.gz
tar -czf ciru-deploy-package-20261203.tar.gz -C ciru-inkling2-ecohash .
echo "== rebuilt =="
ls -la ciru-deploy-package-20261203.tar.gz
tar -tzf ciru-deploy-package-20261203.tar.gz
# verify round-trip
TD=$(mktemp -d); tar -xzf ciru-deploy-package-20261203.tar.gz -C "$TD"
diff -rq ciru-inkling2-ecohash "$TD" && echo "ROUNDTRIP OK" || echo "ROUNDTRIP DIFF"
rm -rf "$TD"
sha256sum ciru-deploy-package-20261203.tar.gz
