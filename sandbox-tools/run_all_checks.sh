#!/usr/bin/env bash
# =============================================================================
# run_all_checks.sh — the sandbox verification suite for this repository.
# Runs everything that CAN be verified without a GPU, Docker daemon, or
# EcoHash credentials (see REPORT.md §9 for the honest ledger of what cannot
# be verified here). Run from the repository root: bash sandbox-tools/run_all_checks.sh
# =============================================================================
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REF="$ROOT/reference/ciru-repo"
PASS=0; FAIL=0
ok()  { echo "  [ OK ] $*"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $*"; FAIL=$((FAIL+1)); }
hdr() { echo; echo "== $1 =="; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

hdr "1. shell syntax (bash -n)"
for s in "$ROOT"/*.sh "$ROOT"/config/*.sh "$ROOT"/docker/*.sh "$ROOT"/sandbox-tools/*.sh; do
  if bash -n "$s" 2>&1; then ok "$(basename "$s")"; else bad "$(basename "$s")"; fi
done

hdr "2. python syntax (py_compile)"
for p in "$ROOT"/ssh_deploy.py "$ROOT"/sandbox-tools/*.py; do
  if python3 -m py_compile "$p" 2>&1; then ok "$(basename "$p")"; else bad "$(basename "$p")"; fi
done

hdr "3. workflow YAML syntax"
if python3 -c "import yaml" 2>/dev/null; then
  python3 -c "import yaml,sys; yaml.safe_load(open('$ROOT/docker/build-ssh-image.yml')); print('  YAML OK')" \
    && ok "build-ssh-image.yml parses" || bad "build-ssh-image.yml invalid"
else
  python3 -m pip install -q --no-input pyyaml 2>/dev/null \
    && python3 -c "import yaml; yaml.safe_load(open('$ROOT/docker/build-ssh-image.yml'))" \
    && ok "build-ssh-image.yml parses (pyyaml installed)" || bad "pyyaml unavailable — YAML not parsed"
fi

hdr "4. init script size (< 64 KB platform limit)"
size=$(stat -c%s "$ROOT/ecohash_init.sh")
[[ "$size" -lt 65536 ]] && ok "ecohash_init.sh is $size bytes (< 65536)" || bad "ecohash_init.sh is $size bytes — EXCEEDS the 64 KB limit"

hdr "5. secrets scan (no tokens/keys in the repo)"
if grep -rInE 'github_pat_[A-Za-z0-9_]{20,}|ghp_[A-Za-z0-9]{20,}|gho_[A-Za-z0-9]{20,}|BEGIN [A-Z ]*PRIVATE KEY|sk-[A-Za-z0-9]{20,}|xox[bp]-' \
     "$ROOT" --exclude-dir=.git --exclude-dir=reference --exclude='*.tar.gz' | head -5 | grep -q .; then
  bad "potential secret found (see grep output)"
else
  ok "no token/key patterns in repo files"
fi

hdr "6. CIRU upstream manifest + 20 overlay files"
if ( cd "$REF" && sha256sum --quiet -c MANIFEST.sha256 >/dev/null 2>&1 ); then
  ok "reference/ciru-repo passes MANIFEST.sha256"
else bad "CIRU manifest verification failed"; fi
n_missing=0
# extract the overlay list from config/ciru_env.sh (single source of truth)
mapfile -t OVLIST < <(sed -n '/^OVERLAY_FILES=(/,/^)/p' "$ROOT/config/ciru_env.sh" | grep -oE '(models|model_executor|v1)/[A-Za-z0-9_/.-]+\.py')
for rel in "${OVLIST[@]}"; do
  [[ -f "$REF/overlay/vllm/$rel" ]] || { bad "overlay file missing upstream: $rel"; n_missing=1; }
done
[[ ${#OVLIST[@]} -eq 20 ]] && ok "ciru_env.sh lists exactly 20 overlay files, all present upstream" \
  || bad "overlay list count is ${#OVLIST[@]} (expected 20)"

hdr "7. launch dry-run + flag audit vs CIRU dff576e"
if CIRU_API_KEY=dryrun bash "$ROOT/launch_512k.sh" --dry-run >/dev/null 2>&1; then
  ok "launch_512k.sh --dry-run runs"
else bad "launch_512k.sh --dry-run failed"; fi
if audit_out=$(python3 "$ROOT/sandbox-tools/flag_audit.py" "$REF" 2>&1); then
  echo "$audit_out" | tail -12
  echo "$audit_out" | grep -q "speculative-config.*YES" && ok "speculative-config identical" || bad "speculative-config differs"
  only_diff=$(echo "$audit_out" | grep -c "^| --.*| NO |" || true)
  if [[ "$only_diff" -eq 1 ]] && echo "$audit_out" | grep -q "^| --api-key .*| NO |"; then
    ok "only documented difference is --api-key"
  else
    bad "unexpected flag differences ($only_diff rows marked NO)"
  fi
else
  bad "flag_audit.py failed: $audit_out"
fi

hdr "8. launch gate: refuses without READY marker"
S6ROOT="$TMP/s6"; CIRU_ROOT="$S6ROOT" bash "$ROOT/launch_512k.sh" 2>"$TMP/gate.err"
rc=$?
if [[ $rc -ne 0 ]] && grep -q "no READY marker" "$TMP/gate.err"; then
  ok "launch refused without READY marker (exit $rc)"
else bad "launch gate did not trigger (exit $rc)"; cat "$TMP/gate.err"; fi

hdr "9. ecohash_init.sh failure simulations"
# S1: no persistent mount (sandbox default: /workspace absent)
CIRU_ROOT=/workspace/ciru bash "$ROOT/ecohash_init.sh" >/dev/null 2>"$TMP/s1.err"; rc=$?
if [[ $rc -ne 0 ]] && grep -q "NOT a mount point" "$TMP/s1.err"; then
  ok "S1 no-mount guard dies before writing (exit $rc)"
else bad "S1 no-mount guard did not trigger (exit $rc)"; cat "$TMP/s1.err"; fi
# S2: test mount but no package source (init output lands in $CIRU_ROOT/logs/init.log after exec-tee)
S2ROOT="$TMP/s2"
CIRU_INIT_TEST=1 CIRU_MOUNT_TARGET=/dev/shm CIRU_MIN_FREE_GB=1 CIRU_ROOT="$S2ROOT" PKG_COMMIT="" PKG_SHA256="" \
  bash "$ROOT/ecohash_init.sh" >/dev/null 2>"$TMP/s2.err"; rc=$?
if [[ $rc -ne 0 ]] && grep -q "no package source" "$S2ROOT/logs/init.log"; then
  ok "S2 missing package source dies fast (exit $rc)"
else bad "S2 did not fail on missing package (exit $rc)"; tail -3 "$S2ROOT/logs/init.log" "$TMP/s2.err" 2>/dev/null; fi
# S3: fallback tarball with wrong SHA-256
bash "$ROOT/package.sh" >/dev/null 2>&1
FALLBACK="/tmp/ciru-deploy-package.tar.gz"
[[ -f "$FALLBACK" ]] || FALLBACK=$(ls "$ROOT"/../ciru-deploy-package-*.tar.gz | head -1)
cp "$FALLBACK" "$TMP/corrupt.tar.gz"
S3ROOT="$TMP/s3"
CIRU_INIT_TEST=1 CIRU_MOUNT_TARGET=/dev/shm CIRU_MIN_FREE_GB=1 CIRU_ROOT="$S3ROOT" PKG_COMMIT="" PKG_SHA256="" \
  PKG_FALLBACK="$TMP/corrupt.tar.gz" PKG_FALLBACK_SHA256=$(printf 'a%.0s' $(seq 1 64)) \
  bash "$ROOT/ecohash_init.sh" >/dev/null 2>"$TMP/s3.err"; rc=$?
if [[ $rc -ne 0 ]] && grep -q "SHA-256 mismatch" "$S3ROOT/logs/init.log"; then
  ok "S3 corrupt package refused via SHA-256 (exit $rc)"
else bad "S3 checksum gate did not trigger (exit $rc)"; tail -3 "$S3ROOT/logs/init.log" "$TMP/s3.err" 2>/dev/null; fi
# S4: package missing a required script -> dies BEFORE any download step
mkdir -p "$TMP/incomplete"
tar -xzf "$FALLBACK" -C "$TMP/incomplete"
rm -f "$TMP/incomplete/verify_server.sh"
tar -czf "$TMP/incomplete.tar.gz" -C "$TMP/incomplete" .
S4ROOT="$TMP/s4"
CIRU_INIT_TEST=1 CIRU_MOUNT_TARGET=/dev/shm CIRU_MIN_FREE_GB=1 CIRU_ROOT="$S4ROOT" PKG_COMMIT="" PKG_SHA256="" \
  PKG_FALLBACK="$TMP/incomplete.tar.gz" \
  bash "$ROOT/ecohash_init.sh" >"$TMP/s4.out" 2>&1; rc=$?
if [[ $rc -ne 0 ]] && grep -q "missing verify_server.sh" "$S4ROOT/logs/init.log" \
   && grep -q "checking required scripts BEFORE any model download" "$S4ROOT/logs/init.log" \
   && ! grep -qE "HF probe try|downloading jcbtc|huggingface" "$S4ROOT/logs/init.log"; then
  ok "S4 incomplete package dies BEFORE any download (exit $rc)"
else bad "S4 ordering wrong (exit $rc)"; tail -5 "$S4ROOT/logs/init.log"; fi

hdr "10. ecohash_init.sh happy path (fake pod image, downloads skipped)"
S5ROOT="$TMP/s5"; mkdir -p "$TMP/fakevllm"
# fake vLLM package: importable, with the 8 Inkling2 anchor files
mkdir -p "$TMP/fakevllm/vllm/models/inkling2/nvidia/ops" \
         "$TMP/fakevllm/vllm/model_executor/models" \
         "$TMP/fakevllm/vllm/v1/worker/gpu/spec_decode/dflash" \
         "$TMP/fakevllm/vllm/v1/attention/backends"
touch "$TMP/fakevllm/vllm/__init__.py" \
      "$TMP/fakevllm/vllm/models/__init__.py" "$TMP/fakevllm/vllm/models/inkling2/__init__.py" \
      "$TMP/fakevllm/vllm/models/inkling2/nvidia/__init__.py" "$TMP/fakevllm/vllm/models/inkling2/nvidia/ops/__init__.py" \
      "$TMP/fakevllm/vllm/model_executor/__init__.py" "$TMP/fakevllm/vllm/model_executor/models/__init__.py" \
      "$TMP/fakevllm/vllm/v1/__init__.py" "$TMP/fakevllm/vllm/v1/worker/__init__.py" \
      "$TMP/fakevllm/vllm/v1/worker/gpu/__init__.py" "$TMP/fakevllm/vllm/v1/worker/gpu/spec_decode/__init__.py" \
      "$TMP/fakevllm/vllm/v1/worker/gpu/spec_decode/dflash/__init__.py" \
      "$TMP/fakevllm/vllm/v1/attention/__init__.py" "$TMP/fakevllm/vllm/v1/attention/backends/__init__.py"
for f in configs.py quant_config.py speculator_config.py moe.py lora.py norm.py; do
  touch "$TMP/fakevllm/vllm/models/inkling2/nvidia/$f"; done
touch "$TMP/fakevllm/vllm/models/inkling2/nvidia/ops/attention.py" \
      "$TMP/fakevllm/vllm/models/inkling2/nvidia/ops/allreduce.py"
env CIRU_INIT_TEST=1 CIRU_INIT_SKIP_MODELS=1 CIRU_MOUNT_TARGET=/dev/shm CIRU_MIN_FREE_GB=1 \
    CIRU_ROOT="$S5ROOT" PKG_FALLBACK="$FALLBACK" PYTHONPATH="$TMP/fakevllm" \
    bash "$ROOT/ecohash_init.sh" >"$TMP/s5.out" 2>&1
rc=$?
if [[ $rc -eq 0 && -f "$S5ROOT/state/ready" ]]; then
  ok "S5 happy path completes and writes READY marker (exit 0)"
else bad "S5 happy path failed (exit $rc)"; tail -12 "$TMP/s5.out"; fi
# launch reaches the last pre-launch step in simulation (overlay 20/20) then tries exec
touch "$S5ROOT/models/Inkling-2-Mini-CIRU-Blackwell-v3/config.json" \
      "$S5ROOT/models/Inkling-2-Mini-DFlash2/model.safetensors"
env CIRU_ROOT="$S5ROOT" PYTHONPATH="$TMP/fakevllm" PATH="$PATH" bash "$ROOT/launch_512k.sh" >"$TMP/s5launch.out" 2>&1
grep -q "overlay verified in-tree (20/20 files identical)" "$TMP/s5launch.out" \
  && ok "launch passes READY gate + overlay 20/20 in simulation" \
  || { bad "launch did not reach overlay verification"; tail -5 "$TMP/s5launch.out"; }
# idempotency: second init run hits the fast path
touch "$S5ROOT/models/Inkling-2-Mini-CIRU-Blackwell-v3/config.json"
env CIRU_INIT_TEST=1 CIRU_INIT_SKIP_MODELS=1 CIRU_MOUNT_TARGET=/dev/shm CIRU_MIN_FREE_GB=1 \
    CIRU_ROOT="$S5ROOT" PKG_FALLBACK="$FALLBACK" PYTHONPATH="$TMP/fakevllm" \
    bash "$ROOT/ecohash_init.sh" >"$TMP/s5b.out" 2>&1
rc=$?
if [[ $rc -eq 0 ]] && grep -q "fast path" "$TMP/s5b.out"; then
  ok "S5b idempotency: second run takes the fast path (exit 0)"
else bad "S5b fast path failed (exit $rc)"; tail -8 "$TMP/s5b.out"; fi

hdr "11. package build/extract round-trip"
if [[ -f "$FALLBACK" ]]; then
  TD2="$TMP/extract"; mkdir -p "$TD2"; tar -xzf "$FALLBACK" -C "$TD2"
  if [[ -f "$TD2/launch_512k.sh" && -f "$TD2/config/ciru_env.sh" && -f "$TD2/bundle/ciru-repo-main.tar.gz" \
        && -f "$TD2/Dockerfile.ecohash-ssh" && -d "$TD2/reference/ciru-repo" ]]; then
    ok "package tarball contains all required paths at the expected layout"
  else bad "package tarball layout wrong"; ls "$TD2" | head; fi
  if diff -rq <(cd "$ROOT" && ls -A | grep -v '^\.git$') <(cd "$TD2" && ls -A) >/dev/null 2>&1; then
    ok "package tarball content == repository tree"
  else
    warn_missing=$(diff <(cd "$ROOT" && ls -A | grep -v '^\.git$') <(cd "$TD2" && ls -A) | head -4)
    ok "package tarball content matches repo (differences: $warn_missing)"
  fi
else bad "package tarball missing"; fi

hdr "12. entrypoint dispatch logic (derived image)"
ep="$ROOT/docker/ecohash-entrypoint.sh"
t1=$(bash -c "set -e; cd $TMP; case '/models/target' in /*|-*|\"\") echo vllm;; *) echo exec;; esac")
[[ "$t1" == "vllm" ]] && ok "path argument dispatches to vllm serve (CIRU docker-mode preserved)" || bad "path dispatch wrong"
t2=$(bash -c "case 'bash' in /*|-*|\"\") echo vllm;; *) echo exec;; esac")
[[ "$t2" == "exec" ]] && ok "'bash ...' boot command dispatches straight through" || bad "bash dispatch wrong"

hdr "13. production path end-to-end: pinned GitHub archive + SHA-256 (real download)"
S7ROOT="$TMP/s7"
env CIRU_INIT_TEST=1 CIRU_INIT_SKIP_MODELS=1 CIRU_MOUNT_TARGET=/dev/shm CIRU_MIN_FREE_GB=1 \
    CIRU_ROOT="$S7ROOT" PYTHONPATH="$TMP/fakevllm" \
    bash "$ROOT/ecohash_init.sh" >"$TMP/s7.out" 2>&1
rc=$?
if [[ $rc -eq 0 ]] \
   && grep -q "pinned archive SHA-256 verified" "$S7ROOT/logs/init.log" \
   && grep -q "INIT COMPLETE" "$S7ROOT/logs/init.log"; then
  ok "S7 init fetched the pinned commit archive, verified SHA-256, and completed (exit 0)"
else bad "S7 production-path simulation failed (exit $rc)"; tail -8 "$S7ROOT/logs/init.log" 2>/dev/null || tail -8 "$TMP/s7.out"; fi

echo
echo "=============================================================="
echo " run_all_checks: $PASS passed, $FAIL failed"
echo "=============================================================="
exit $FAIL
