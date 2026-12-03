#!/usr/bin/env bash
# =============================================================================
# preflight_check.sh — verify the EcoHash GPU instance before spending time.
# Run: bash preflight_check.sh
#
# Exit status: number of HARD failures (0 = safe to continue). Warnings never
# affect the exit code but everything is printed with [FAIL]/[WARN]/[ OK ].
#
# Semantics of the checks (project requirement):
#   * HARD  = makes the documented deployment impossible or meaningless.
#   * WARN  = needs attention / live validation, but not a stop sign.
# Compute capability 12.0 proves the GPU *family* matches the sm_120 overlay —
# it does NOT prove every CIRU Triton/FlashInfer kernel compiles and runs on
# an RTX PRO 6000; that is validated by the first real boot (verify_server.sh
# checks the four INKLING_SM120_* init lines and a successful 512K serve).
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
echo "  cpu:    $(nproc 2>/dev/null || echo '?') cores (RTX PRO 6000 1-GPU instance docs: 16 vCPU)"
echo "  mem:    $(free -g 2>/dev/null | awk '/^Mem:/{print $2" GiB total"}') (docs: 96 GiB per GPU)"

echo "-- Persistent storage (hard requirement) --"
if grep -qs ' /workspace ' /proc/mounts || findmnt -rn /workspace >/dev/null 2>&1; then
  ok "/workspace is a mount point (cloud drive attached)"
  df -h "$CIRU_ROOT" 2>/dev/null | tail -1 | awk -v root="$CIRU_ROOT" '{printf "  mount for %s: %s total, %s free\n", root, $2, $4}'
  free_gb=$(df -BG --output=size,avail "$CIRU_ROOT" 2>/dev/null | tail -1 | awk '{gsub(/G/,"",$2); print $2}')
  if [[ -n "${free_gb:-}" && "${free_gb}" -ge "$MIN_MODEL_DISK_GB" ]]; then
    ok "free disk ${free_gb} GB >= ${MIN_MODEL_DISK_GB} GB needed for checkpoints"
    if [[ "${free_gb:-0}" -lt 30 ]]; then
      warn "only ${free_gb} GB free — recommended drive tier is ${CLOUD_DRIVE_RECOMMEND_GB} GB (fixed tiers: 50/100/200/300/400/500 GB)"
    fi
  else
    bad "free disk ${free_gb:-?} GB < ${MIN_MODEL_DISK_GB} GB needed for checkpoints (attach a larger drive tier)"
  fi
else
  bad "/workspace is NOT a mount point — checkpoints would land in ephemeral container storage. Attach a Cloud Drive at /workspace."
fi

echo "-- GPU --"
GPU_DESC="?"
if command -v nvidia-smi >/dev/null 2>&1; then
  nvidia-smi -L 2>/dev/null | while read -r l; do echo "  $l"; done
  gpu_name=$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1)
  driver_ver=$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -1)
  vram=$(nvidia-smi --query-gpu=memory.total --format=csv,noheader 2>/dev/null | head -1)
  gpu_count=$(nvidia-smi --list-gpus 2>/dev/null | wc -l)
  GPU_DESC="${gpu_name:-?} | driver ${driver_ver:-?} | VRAM ${vram:-?}"
  ok "GPU: ${GPU_DESC}"
  [[ "${gpu_count:-0}" == "1" ]] && ok "exactly 1 GPU visible (matches TP=1)" || warn "found ${gpu_count:-?} GPUs — the documented preset assumes exactly 1"
  # sm_120 expectation (RTX 5090 and RTX PRO 6000 Blackwell are both CC 12.0)
  cc=$(nvidia-smi --query-gpu=compute_cap --format=csv,noheader 2>/dev/null | head -1)
  if [[ -n "${cc:-}" ]]; then
    if [[ "${cc}" == "12.0" ]]; then ok "compute capability ${cc} == sm_120 — matches the CIRU sm_120 overlay family (GB202)"
    else bad "compute capability ${cc} != 12.0 — the CIRU sm_120 overlay targets sm_120 only"; fi
    [[ "${gpu_name:-}" == *"RTX PRO 6000"* ]] || warn "GPU name is '${gpu_name:-?}', not an RTX PRO 6000 — CIRU validates only RTX 5090; kernel behaviour on this SKU is a first-boot question"
  else
    warn "could not query compute capability"
  fi
  major=${driver_ver%%.*}
  if [[ -n "${major:-}" && "${major}" -ge 580 ]]; then
    ok "driver ${driver_ver} >= 580 (native CUDA 13 userland support)"
  elif [[ -n "${major:-}" && "${major}" -ge 570 ]]; then
    warn "driver ${driver_ver} >= 570 but < 580: CUDA 13.0.3 userland typically needs r580+ (image has VLLM_ENABLE_CUDA_COMPATIBILITY=0; compat path exists at /usr/local/cuda/compat) — first-boot question"
  else
    warn "driver ${driver_ver:-?}: CIRU INSTALL.md requires >= 570 — verify CUDA compatibility at first boot"
  fi
else
  bad "nvidia-smi not found — no usable GPU"
fi

echo "-- CUDA from PyTorch --"
if python3 -c "import torch" >/dev/null 2>&1; then
  ok "torch importable: $(python3 -c "import torch; print(torch.__version__)" 2>/dev/null || echo '?')"
  tinfo=$(python3 - <<'PY'
import torch
ok = torch.cuda.is_available()
print(f"{int(ok)}", end="|")
if ok:
    p = torch.cuda.get_device_properties(0)
    print(f"{p.name}|sm_{p.major}{p.minor}|{round(p.total_memory/2**30,1)}GiB|cuda{torch.version.cuda}", end="")
PY
) || tinfo=""
  if [[ "${tinfo%%|*}" == "1" ]]; then
    ok "torch.cuda.is_available() = true (${tinfo#*|})"
    tcc="${tinfo#*|}"; tcc="${tcc#*sm_}"; tcc="${tcc%%|*}"
    [[ "$tcc" == "120" ]] || bad "torch reports compute capability sm_${tcc} != 120"
  else
    bad "torch.cuda.is_available() = false — CUDA/device mismatch, deployment cannot run"
  fi
else
  bad "PyTorch not importable — pod is not the pinned CIRU vLLM image"
fi

echo "-- Python / vLLM (pod-image mode) --"
MODE_VERDICT="none"
if command -v python3 >/dev/null 2>&1; then
  ok "python3: $(python3 -V 2>&1)"
  vllm_site=$(python3 -c "import vllm, os; print(os.path.dirname(vllm.__file__))" 2>/dev/null || true)
  if [[ -n "${vllm_site:-}" ]]; then
    ok "vLLM importable: ${vllm_site} (version $(python3 -c "import vllm; print(vllm.__version__)" 2>/dev/null || echo '?'))"
    MODE_VERDICT="pod-image"
    missing_base=0
    for rel in "${OVERLAY_BASE_FILES[@]}"; do
      [[ -f "${vllm_site}/${rel}" ]] || { bad "CIRU base file missing in this vLLM: ${rel}"; missing_base=1; }
    done
    [[ $missing_base -eq 0 ]] && ok "Inkling2 base tree present (8/8 anchors) — this is the CIRU-pinned vLLM build"
    # All 20 overlay files, compared byte-for-byte with the staged repo
    if [[ -d "$CIRU_REPO_DIR/overlay/vllm" ]]; then
      n_ok=0; n_bad=0
      for rel in "${OVERLAY_FILES[@]}"; do
        if cmp -s "$CIRU_REPO_DIR/overlay/vllm/$rel" "${vllm_site}/${rel}" 2>/dev/null; then n_ok=$((n_ok+1)); else n_bad=$((n_bad+1)); [[ -f "${vllm_site}/${rel}" ]] || bad "overlay not bound (missing in vLLM): $rel"; fi
      done
      [[ $n_bad -eq 0 ]] && ok "all 20 overlay files bound byte-identical (${n_ok}/20)" || warn "overlay binding incomplete (${n_ok}/20 identical) — run prepare_ciru.sh"
    else
      warn "staged CIRU repo overlay not found at $CIRU_REPO_DIR/overlay/vllm (init not run yet)"
    fi
  else
    warn "vLLM not importable from python3 — pod is not running the pinned CIRU image"
  fi
  command -v vllm >/dev/null 2>&1 && ok "vllm CLI: $(command -v vllm)" || warn "vllm CLI not on PATH"
else
  bad "python3 not found"
fi

echo "-- Docker (docker-mode fallback) --"
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
  ok "docker usable"
  if docker run --rm --gpus all "${IMAGE}@${IMAGE_DIGEST}" \
      python3 -c 'import torch; p=torch.cuda.get_device_properties(0); print("  in-container:", p.name, f"sm_{p.major}{p.minor}", round(p.total_memory/1024**3,1), "GiB")' >/dev/null 2>&1; then
    ok "container reaches GPU (CIRU INSTALL.md smoke test)"
  else
    warn "container GPU smoke test failed (nvidia-container-toolkit may be missing)"
  fi
  [[ "$MODE_VERDICT" == "none" ]] && MODE_VERDICT="docker-mode"
else
  warn "docker unavailable — pod-image mode expected on EcoHash"
fi
if [[ "$MODE_VERDICT" == "none" ]]; then
  bad "neither pod-image (vLLM+Inkling2 tree) nor docker-mode is available — recreate the instance with image ${IMAGE}@${IMAGE_DIGEST} or ${SSH_IMAGE}"
else
  ok "deployment mode supported: ${MODE_VERDICT}"
fi

echo "-- Required tools / packages --"
for t in curl openssl sha256sum python3 pip3 findmnt; do
  command -v "$t" >/dev/null 2>&1 && ok "tool: $t" || bad "missing tool: $t"
done
if command -v hf >/dev/null 2>&1 || command -v huggingface-cli >/dev/null 2>&1 || python3 -c "import huggingface_hub" >/dev/null 2>&1; then
  ok "huggingface_hub CLI/library present"
else
  warn "huggingface_hub not installed yet (init/setup installs it)"
fi

echo "-- Network --"
hf_code=$(curl -s -o /dev/null -m 15 -w "%{http_code}" "https://huggingface.co/api/models/${HF_DFLASH2}" || true)
if [[ "$hf_code" == "200" ]]; then ok "Hugging Face API -> HTTP 200 (${HF_DFLASH2} reachable)"
else warn "Hugging Face API -> HTTP ${hf_code:-timeout} — model downloads may fail (init probes 3x and stops)"; fi
dh_code=$(curl -s -o /dev/null -m 15 -w "%{http_code}" "https://registry-1.docker.io/v2/" || true)
if [[ "$dh_code" == "401" || "$dh_code" == "200" ]]; then ok "Docker Hub registry reachable (HTTP $dh_code; 401 = auth wall, normal)"
else warn "Docker Hub registry -> HTTP ${dh_code:-timeout} — only matters for docker-mode pulls"; fi
gh_code=$(curl -s -o /dev/null -m 15 -w "%{http_code}" "https://codeload.github.com/${PKG_REPO}/tar.gz/main" || true)
if [[ "$gh_code" == "200" ]]; then ok "GitHub codeload reachable for ${PKG_REPO} (repo public — init package fetch will work)"
elif [[ "$gh_code" == "404" ]]; then warn "GitHub codeload -> 404: ${PKG_REPO} is private or missing — init must use the manual package tarball fallback"
else warn "GitHub codeload -> HTTP ${gh_code:-timeout}"; fi

echo "-- Staged assets on persistent storage --"
for d in "$TARGET_MODEL_DIR" "$DFLASH2_DIR" "$CIRU_REPO_DIR" "$DEPLOY_DIR"; do
  if [[ -d "$d" ]]; then ok "$(du -sh "$d" 2>/dev/null | cut -f1)  $d"
  else warn "not present yet: $d"; fi
done
if [[ -f "$TARGET_MODEL_DIR/WEIGHTS.sha256" ]]; then
  (cd "$TARGET_MODEL_DIR" && sha256sum --quiet -c WEIGHTS.sha256 >/dev/null 2>&1) \
    && ok "target bundle WEIGHTS.sha256 verification PASSED" || bad "target bundle WEIGHTS.sha256 verification FAILED"
fi
if [[ -f "$DFLASH2_DIR/model.safetensors" ]]; then
  got=$(stat -c%s "$DFLASH2_DIR/model.safetensors" 2>/dev/null || echo 0)
  [[ "$got" -eq "$DFLASH2_SIZE_BYTES" ]] && ok "DFlash2 model.safetensors size ${got} B == expected" \
    || bad "DFlash2 model.safetensors is ${got} B, expected ${DFLASH2_SIZE_BYTES} B"
fi

echo "=============================================================="
echo " GPU under test: ${GPU_DESC}"
echo " preflight summary: $FAIL hard failures, $WARN warnings"
[[ $FAIL -eq 0 ]] || echo " FIX HARD FAILURES BEFORE CONTINUING (see DEPLOYMENT_NOTES.md)."
echo " NOTE: CC 12.0 + driver checks do NOT prove CIRU's sm_120 kernels run on"
echo " this SKU — the first real boot must validate Triton/FlashInfer compile,"
echo " model load, Vision and DFlash 2 (verify_server.sh does exactly that)."
echo "=============================================================="
exit $FAIL
