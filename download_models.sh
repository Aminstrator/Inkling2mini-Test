#!/usr/bin/env bash
# =============================================================================
# download_models.sh — fetch the two checkpoints into persistent storage.
#   1. jcbtc/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV  (~18.3 GB, pre-quantized NVFP4)
#      -> $TARGET_MODEL_DIR   (verified with the bundle's own WEIGHTS.sha256
#                              and MANIFEST.sha256)
#   2. incoai/Inkling-2-Mini-DFlash2               (~0.5 GB drafter)
#      -> $DFLASH2_DIR        (size-gated against the HF-verified byte count,
#                              sha256 recorded to $STATE_DIR for later boots)
#
# Model revisions: the bundle IS the documented pre-quantized release of the
# official Inkling-2-Mini (base thinkingmachines/Inkling-2-Mini rev 6e7c8248),
# so no revision override is needed or used.
#
# Failure semantics (project requirement):
#   * refuses to run if /workspace is not a mounted cloud drive
#   * probes Hugging Face connectivity first (3 tries) — never half-starts
#   * interrupted downloads RESUME (hf download); re-run this script
#   * failed checksums STOP immediately (non-zero exit, no partial success)
#   * already-verified artifacts are skipped (idempotent; also called from
#     ecohash_init.sh, which stores the same stage markers)
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/config/ciru_env.sh"
ciru_ensure_dirs
echo "== download_models =="

# --- Persistent storage guard -------------------------------------------------
WS="${CIRU_MOUNT_TARGET:-/workspace}"   # override is FOR SANDBOX TESTS ONLY (needs CIRU_INIT_TEST=1)
if [[ "$WS" != "/workspace" && "${CIRU_INIT_TEST:-0}" != "1" ]]; then
  echo "ERROR: CIRU_MOUNT_TARGET override is only allowed with CIRU_INIT_TEST=1 (sandbox testing)." >&2
  exit 1
fi
if ! findmnt -rn "$WS" >/dev/null 2>&1 && ! grep -qs " ${WS} " /proc/mounts; then
  echo "ERROR: $WS is not a mount point — refusing to download ~19 GB into ephemeral container storage." >&2
  echo "       Attach a Cloud Drive (fixed tiers: ${CLOUD_DRIVE_SIZES[*]} GB) mounted at /workspace." >&2
  exit 1
fi

# --- Disk budget ---------------------------------------------------------------
free_gb=$(df -BG --output=avail "$MODEL_ROOT" 2>/dev/null | tail -1 | tr -dc '0-9')
need_gb=$MIN_MODEL_DISK_GB
if [[ -n "${free_gb:-}" && "${free_gb}" -lt "$need_gb" ]]; then
  echo "ERROR: ${free_gb} GB free on ${MODEL_ROOT}, ${need_gb} GB required." >&2
  echo "       EcoHash Cloud Drive tiers: ${CLOUD_DRIVE_SIZES[*]} GB (≈\$0.10/GB/mo → 50 GB ≈ \$5/mo)." >&2
  exit 1
fi
echo "disk ok: ${free_gb:-?} GB free >= ${need_gb} GB required"

# --- HF connectivity probe (fail fast, 3 tries) --------------------------------
hf_ok=""
for i in 1 2 3; do
  code=$(curl -s -o /dev/null -m 15 -w '%{http_code}' "https://huggingface.co/api/models/${HF_DFLASH2}" || true)
  [[ "$code" == "200" ]] && { hf_ok=1; break; }
  echo "HF probe try $i: HTTP ${code:-none}; retrying"; sleep 5
done
[[ -n "$hf_ok" ]] || { echo "ERROR: Hugging Face unreachable (last HTTP ${code:-none}) — no download attempted." >&2; exit 1; }

# --- HF CLI --------------------------------------------------------------------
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

# --- Target bundle -------------------------------------------------------------
if [[ -f "$TARGET_MODEL_DIR/WEIGHTS.sha256" ]] && (cd "$TARGET_MODEL_DIR" && sha256sum --quiet -c WEIGHTS.sha256 >/dev/null 2>&1); then
  echo "SKIP target bundle: already verified at $TARGET_MODEL_DIR"
else
  echo "downloading $HF_BUNDLE -> $TARGET_MODEL_DIR  (~18.3 GB, minutes in a datacenter; resumes if interrupted)"
  "$HF_BIN" download "$HF_BUNDLE" --local-dir "$TARGET_MODEL_DIR" \
    || { echo "ERROR: bundle download failed — re-run to resume." >&2; exit 1; }
  echo "verifying WEIGHTS.sha256 + MANIFEST.sha256..."
  ( cd "$TARGET_MODEL_DIR" && sha256sum --quiet -c WEIGHTS.sha256 && sha256sum --quiet -c MANIFEST.sha256 && echo "Bundle Verified OK" ) \
    || { echo "ERROR: bundle checksum verification FAILED." >&2; exit 1; }
  rm -rf "$TARGET_MODEL_DIR/.cache"   # hf resume metadata not needed once verified
fi
ciru_mark models_ok "$TARGET_MODEL_DIR"

# --- DFlash 2 drafter ----------------------------------------------------------
if [[ -f "$DFLASH2_DIR/model.safetensors" && -f "$DFLASH2_DIR/config.json" ]] && ciru_marked dflash2_ok; then
  want=$(cat "$STATE_DIR/dflash2_ok")
  have=$(sha256sum "$DFLASH2_DIR/model.safetensors" | cut -d' ' -f1)
  if [[ "$have" == "$want" ]]; then
    echo "SKIP drafter: already present + hash matches recorded state"
  else
    echo "drafter hash changed vs recorded state — re-downloading"
    rm -rf "$DFLASH2_DIR"
  fi
fi
if [[ ! -f "$DFLASH2_DIR/model.safetensors" ]]; then
  echo "downloading $HF_DFLASH2 -> $DFLASH2_DIR  (~0.5 GB)"
  "$HF_BIN" download "$HF_DFLASH2" --local-dir "$DFLASH2_DIR" \
    || { echo "ERROR: drafter download failed — re-run to resume." >&2; exit 1; }
fi
got_bytes=$(stat -c%s "$DFLASH2_DIR/model.safetensors")
[[ "$got_bytes" -eq "$DFLASH2_SIZE_BYTES" ]] || { echo "ERROR: drafter model.safetensors is $got_bytes bytes, expected $DFLASH2_SIZE_BYTES." >&2; exit 1; }
[[ -f "$DFLASH2_DIR/config.json" ]] || { echo "ERROR: drafter config.json missing." >&2; exit 1; }
dsha=$(sha256sum "$DFLASH2_DIR/model.safetensors" | cut -d' ' -f1)
ciru_mark dflash2_ok "$dsha"
echo "$dsha  $DFLASH2_DIR/model.safetensors" | tee "$RESULT_DIR/dflash2.sha256"

# --- Summary -------------------------------------------------------------------
echo "== download_models done =="
du -sh "$TARGET_MODEL_DIR" "$DFLASH2_DIR"
ls -1 "$TARGET_MODEL_DIR" | head -30
