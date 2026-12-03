#!/usr/bin/env bash
# =============================================================================
# preflight_check.sh — verify the EcoHash GPU instance before spending time.
# Run: bash preflight_check.sh
# Exits non-zero only on blockers that make deployment impossible.
# =============================================================================
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=config/ciru_env.sh
source "${SCRIPT_DIR}/config/ciru_env.sh"
ciru_ensure_dirs

FAIL=0
WARN=0
ok()   { echo "  [ OK ] $*"; }
bad()  { echo "  [FAIL] $*"; FAIL=$((FAIL+1)); }
warn() { echo "  [WARN] $*"; WARN=$((WARN+1)); }

echo "=============================================================="
echo " CIRU Inkling-2-Mini · EcoHash preflight  ($(date -u '+%Y-%m-%d %H:%M:%SZ'))"
echo "=============================================================="

echo "-- Host --"
ok "hostname: $(hostname 2>/dev/null || echo unknown)"
echo "  kernel: $(uname -srmo)"
echo "  cpu:    $(nproc 2>/dev/null || echo '?') cores"
echo "  mem:    $(free -g 2>/dev/null | awk '/^Mem:/{print $2" GiB total"}')"
echo "-- Disk --"
df -h "$CIRU_ROOT" 2>/dev/null | tail -1 | awk -v root="$CIRU_ROOT" '{
  printf "  mount for %s: %s total, %s free\n", root, $2, $4
}'
free_gb=$(df -BG --output=size,avail "$CIRU_ROOT" 2>/dev/null | tail -1 | awk '{gsub(/G/,"",$2); print $2}')
if [[ -n "${free_gb:-}" && "${free_gb}" -ge "$MIN_MODEL_DISK_GB" ]]; then
  ok "free disk ${free_gb} GB >= ${MIN_MODEL_DISK_GB} GB needed for checkpoints"
else
  bad "free disk ${free_gb:-?} GB < ${MIN_MODEL_DISK_GB} GB needed for checkpoints (attach larger cloud drive)"
fi

echo "-- GPU --"
if command -v nvidia-smi >/dev/null 2>&1; then
  nvidia-smi -L 2>/dev/null | while read -r l; do echo "  $l"; done
  gpu_name=$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1)
  driver_ver=$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -1)
  vram=$(nvidia-smi --query-gpu=memory.total --format=csv,noheader 2>/dev/null | head -1)
  ok "GPU: ${gpu_name:-?} | driver ${driver_ver:-?} | VRAM ${vram:-?}"
  # sm_120 expectation (RTX 5090 and RTX PRO 6000 Blackwell are both CC 12.0)
  cc=$(nvidia-smi --query-gpu=compute_cap --format=csv,noheader 2>/dev/null | head -1)
  if [[ -n "${cc:-}" ]]; then
    if [[ "${cc}" == "12.0" ]]; then ok "compute capability ${cc} == sm_120 as required by the CIRU sm_120 overlay"
    else bad "compute capability ${cc} != 12.0 — the CIRU sm_120 overlay targets sm_120 only"; fi
  else warn "could not query compute capability"
  fi
  major=${driver_ver%%.*}
  if [[ -n "${major:-}" && "${major}" -ge 570 ]]; then ok "driver ${driver_ver} >= 570 (CIRU requirement)"
  else warn "driver ${driver_ver:-?}: CIRU INSTALL.md requires >= 570 — verify CUDA compatibility"; fi
else
  bad "nvidia-smi not found — no usable GPU"
fi

echo "-- Python / vLLM (pod-image mode) --"
if command -v python3 >/dev/null 2>&1; then
  ok "python3: $(python3 -V 2>&1)"
  vllm_site=$(python3 -c "import vllm, os; print(os.path.dirname(vllm.__file__))" 2>/dev/null || true)
  if [[ -n "${vllm_site:-}" ]]; then
    ok "vLLM importable: ${vllm_site}"
    python3 -c "import vllm; print('  vllm version:', vllm.__version__)" 2>/dev/null || true
    missing_base=0
    for rel in "${OVERLAY_BASE_FILES[@]}"; do
      [[ -f "${vllm_site}/${rel}" ]] || { bad "CIRU base file missing in this vLLM: ${rel}"; missing_base=1; }
    done
    [[ $missing_base -eq 0 ]] && ok "Inkling2 base tree present — this is the CIRU-pinned vLLM build (pod-image mode viable)"
  else
    warn "vLLM not importable from python3 — pod is not running the pinned CIRU image"
  fi
else
  warn "python3 not found"
fi
command -v vllm >/dev/null 2>&1 && ok "vllm CLI: $(command -v vllm)" || true

echo "-- Docker (docker-mode fallback) --"
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
  ok "docker usable"
  if docker run --rm --gpus all "${IMAGE}@${IMAGE_DIGEST}" \
      python3 -c 'import torch; p=torch.cuda.get_device_properties(0); print("  in-container:", p.name, f"sm_{p.major}{p.minor}", round(p.total_memory/1024**3,1), "GiB")' >/dev/null 2>&1; then
    ok "container reaches GPU (CIRU INSTALL.md smoke test)"
  else
    warn "container GPU smoke test failed (nvidia-container-toolkit may be missing)"
  fi
else
  warn "docker unavailable — will use pod-image mode (expected on EcoHash pods)"
fi

echo "-- Network --"
for url in "https://github.com" "https://codeload.github.com" "https://huggingface.co" "https://registry-1.docker.io" "https://pypi.org"; do
  code=$(curl -s -o /dev/null -m 12 -w "%{http_code}" "$url" || true)
  if [[ "${code}" == "200" || "${code}" == "301" || "${code}" == "308" || "${code}" == "401" || "${code}" == "302" ]]; then
    ok "$url -> HTTP $code"
  else
    warn "$url -> HTTP ${code:-timeout} (downloads from this source may need the fallback path)"
  fi
done

echo "-- Staged assets on persistent storage --"
for d in "$TARGET_MODEL_DIR" "$DFLASH2_DIR" "$CIRU_REPO_DIR" "$DEPLOY_DIR"; do
  if [[ -d "$d" ]]; then ok "$(du -sh "$d" 2>/dev/null | cut -f1)  $d"
  else warn "not present yet: $d"; fi
done
if [[ -f "$TARGET_MODEL_DIR/WEIGHTS.sha256" ]]; then
  (cd "$TARGET_MODEL_DIR" && sha256sum --quiet -c WEIGHTS.sha256 >/dev/null 2>&1) \
    && ok "WEIGHTS.sha256 verification PASSED" || bad "WEIGHTS.sha256 verification FAILED"
fi

echo "=============================================================="
echo " preflight summary: $FAIL failures, $WARN warnings"
[[ $FAIL -eq 0 ]] || echo " FIX FAILURES BEFORE CONTINUING (see DEPLOYMENT_NOTES.md)."
echo "=============================================================="
exit $FAIL
