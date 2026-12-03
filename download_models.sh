#!/usr/bin/env bash
# =============================================================================
# download_models.sh — fetch the two checkpoints into persistent storage.
#   1. jcbtc/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV  (~18.3 GB, pre-quantized NVFP4)
#      -> $TARGET_MODEL_DIR   (verified with the bundle's own WEIGHTS.sha256
#                              and MANIFEST.sha256)
#   2. incoai/Inkling-2-Mini-DFlash2               (~0.5 GB drafter)
#      -> $DFLASH2_DIR
#
# Model revisions: the bundle IS the documented pre-quantized release of the
# official Inkling-2-Mini (base thinkingmachines/Inkling-2-Mini rev 6e7c8248),
# so no revision override is needed or used.
#
# Resume-safe: re-running skips complete downloads (hf download resumes).
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/config/ciru_env.sh"
ciru_ensure_dirs
echo "== download_models =="

# --- Disk budget -------------------------------------------------------------
free_gb=$(df -BG --output=avail "$MODEL_ROOT" 2>/dev/null | tail -1 | tr -dc '0-9')
need_gb=$MIN_MODEL_DISK_GB
if [[ -n "${free_gb:-}" && "${free_gb}" -lt "$need_gb" ]]; then
  echo "ERROR: ${free_gb} GB free on ${MODEL_ROOT}, ${need_gb} GB required." >&2
  echo "       Attach a bigger cloud drive (EcoHash storage: ~\$0.10/GB/mo)." >&2
  exit 1
fi
echo "disk ok: ${free_gb:-?} GB free >= ${need_gb} GB required"

# --- HF CLI ------------------------------------------------------------------
HF_BIN="$(command -v hf || true)"
[[ -z "${HF_BIN}" ]] && HF_BIN="$(command -v huggingface-cli || true)"
if [[ -z "${HF_BIN}" ]]; then
  echo "installing huggingface-hub CLI..."
  command -v uv >/dev/null 2>&1 && uv pip install --system -q "huggingface_hub[cli]" || python3 -m pip install -q --no-input "huggingface_hub[cli]"
  HF_BIN="$(command -v hf || command -v huggingface-cli)"
fi
export HF_HUB_ENABLE_HF_TRANSFER=1   # fast path if hf_transfer installed; falls back silently otherwise
# The bundle is public: no HF token required. Do NOT put tokens here.
unset HF_TOKEN 2>/dev/null || true

# --- Target bundle -----------------------------------------------------------
if [[ -f "$TARGET_MODEL_DIR/WEIGHTS.sha256" ]] && (cd "$TARGET_MODEL_DIR" && sha256sum --quiet -c WEIGHTS.sha256 >/dev/null 2>&1); then
  echo "SKIP target bundle: already verified at $TARGET_MODEL_DIR"
else
  echo "downloading $HF_BUNDLE -> $TARGET_MODEL_DIR  (~18.3 GB, minutes in a datacenter)"
  "$HF_BIN" download "$HF_BUNDLE" --local-dir "$TARGET_MODEL_DIR"
  echo "verifying WEIGHTS.sha256 + MANIFEST.sha256..."
  ( cd "$TARGET_MODEL_DIR" \
      && sha256sum --quiet -c WEIGHTS.sha256 \
      && sha256sum --quiet -c MANIFEST.sha256 \
      && echo "Bundle Verified OK" )
fi

# --- DFlash 2 drafter --------------------------------------------------------
if [[ -f "$DFLASH2_DIR/model.safetensors" && -f "$DFLASH2_DIR/config.json" ]]; then
  echo "SKIP drafter: already present at $DFLASH2_DIR"
else
  echo "downloading $HF_DFLASH2 -> $DFLASH2_DIR  (~0.5 GB)"
  "$HF_BIN" download "$HF_DFLASH2" --local-dir "$DFLASH2_DIR"
fi
sha256sum "$DFLASH2_DIR/model.safetensors" | tee "$RESULT_DIR/dflash2.sha256"

# --- Summary -----------------------------------------------------------------
echo "== download_models done =="
du -sh "$TARGET_MODEL_DIR" "$DFLASH2_DIR"
ls -1 "$TARGET_MODEL_DIR" | head -30
