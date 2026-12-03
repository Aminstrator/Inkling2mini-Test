#!/usr/bin/env bash
# verify_package.sh — post-crash integrity verification of all deployment assets
set -uo pipefail
PKG=/home/z/my-project/download/ciru-inkling2-ecohash
REPO=/home/z/my-project/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV
TAR=/home/z/my-project/download/ciru-deploy-package-20261203.tar.gz

echo "== 1. shell syntax =="
for s in "$PKG"/*.sh "$PKG"/config/*.sh; do
  if bash -n "$s" 2>&1; then echo "  OK   $(basename "$s")"; else echo "  FAIL $(basename "$s")"; fi
done

echo "== 2. python syntax =="
python3 -m py_compile "$PKG/ssh_deploy.py" && echo "  OK   ssh_deploy.py"

echo "== 3. repo MANIFEST verification =="
( cd "$REPO" && sha256sum --quiet -c MANIFEST.sha256 && echo "  OK   all 30 files match MANIFEST.sha256" )

echo "== 4. overlay count in repo =="
n=$(cd "$REPO/overlay/vllm" && find . -type f -name '*.py' | wc -l)
echo "  overlay py files in repo: $n"
expected=0
while IFS= read -r rel; do
  [[ -f "$REPO/overlay/vllm/$rel" ]] || echo "  MISSING in repo: $rel"
  expected=$((expected+1))
done < <(sed -n '/^OVERLAY_FILES=(/,/^)/p' "$PKG/config/ciru_env.sh" | grep -oP '(models|model_executor|v1)/[\w/.-]+\.py')
echo "  expected overlay files listed in ciru_env.sh: $expected"

echo "== 5. bundled repo tarball vs clone =="
TD=$(mktemp -d)
tar -xzf "$PKG/bundle/ciru-repo-main.tar.gz" -C "$TD"
for f in README.md INSTALL.md scripts/serve.sh Dockerfile MANIFEST.sha256; do
  a=$(sha256sum "$REPO/$f" | cut -d' ' -f1)
  b=$(sha256sum "$TD/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV-main/$f" | cut -d' ' -f1)
  [[ "$a" == "$b" ]] && echo "  OK   $f identical" || echo "  FAIL $f differs"
done
rm -rf "$TD"

echo "== 6. package tarball vs package dir =="
TD2=$(mktemp -d)
tar -xzf "$TAR" -C "$TD2"
diff -rq "$PKG" "$TD2" >/dev/null 2>&1 && echo "  OK   tarball == package dir" || { echo "  DIFF tarball vs dir:"; diff -rq "$PKG" "$TD2" | head -10; }
rm -rf "$TD2"

echo "== 7. sizes =="
du -sh "$PKG" "$TAR" "$REPO" 2>/dev/null
echo "== verification done =="
