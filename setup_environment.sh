#!/usr/bin/env bash
# =============================================================================
# setup_environment.sh — bring the EcoHash instance into a deployable state.
#
# Modes (auto-detected):
#   pod-image   : the pod IS the pinned CIRU image (vllm/vllm-openai:inkling-2-mini).
#                 Nothing to install; verify vLLM + Inkling2 tree; install HF CLI
#                 helpers if missing; create persistent cache dirs.
#   docker-mode : docker is usable inside the pod; the pinned image will be
#                 pulled by digest and used via CIRU's own scripts/serve.sh.
#
# This script NEVER installs a different vLLM build: the CIRU overlay patches
# 20 files onto a custom vLLM that already contains the Inkling2 base tree
# (vllm/models/inkling2/...). Stock PyPI vLLM lacks that tree and would break.
#
# EcoHash platform note: changes under /etc or /usr/local do NOT persist
# across pod boots (container FS is ephemeral; docs.ecohash.com init-scripts).
# The overlay binding in prepare_ciru.sh is therefore re-run by ecohash_init.sh
# on every boot — it is idempotent and takes seconds.
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/config/ciru_env.sh"
ciru_ensure_dirs
echo "== setup_environment =="

MODE="unknown"

# --- Detect pod-image mode ---------------------------------------------------
if python3 -c "import vllm" >/dev/null 2>&1; then
  VLLM_SITE=$(python3 -c "import vllm, os; print(os.path.dirname(vllm.__file__))")
  MODE="pod-image"
  echo "mode: pod-image (vLLM at ${VLLM_SITE})"
  echo "python: $(python3 -V 2>&1)"
  python3 -c "import vllm; print('vllm:  ', vllm.__version__)" || true

  missing=0
  for rel in "${OVERLAY_BASE_FILES[@]}"; do
    if [[ ! -f "${VLLM_SITE}/${rel}" ]]; then
      echo "  MISSING base file: ${VLLM_SITE}/${rel}" >&2
      missing=1
    fi
  done
  if [[ $missing -eq 1 ]]; then
    echo "ERROR: the running vLLM has no Inkling2 base tree." >&2
    echo "       This pod is NOT running the pinned CIRU image." >&2
    echo "       Recreate the instance with image ${IMAGE}@${IMAGE_DIGEST}" >&2
    echo "       (see README.md 'EcoHash launch recipe')." >&2
    exit 3
  fi
  echo "Inkling2 base tree verified (8/8 anchor files present)."

  # HF CLI helpers (safe to install into the pod; not a vLLM change).
  # Skipped when model downloads are skipped (CIRU_INIT_SKIP_MODELS=1, sandbox/CI).
  if [[ "${CIRU_INIT_SKIP_MODELS:-0}" != "1" ]]; then
    if ! command -v hf >/dev/null 2>&1 && ! python3 -c "import huggingface_hub" >/dev/null 2>&1; then
      echo "installing huggingface-hub CLI..."
      if command -v uv >/dev/null 2>&1; then uv pip install --system -q "huggingface_hub[cli]" hf_transfer
      else python3 -m pip install -q --no-input "huggingface_hub[cli]" hf_transfer; fi
    fi
    python3 -c "import hf_transfer" >/dev/null 2>&1 || {
      command -v uv >/dev/null 2>&1 && uv pip install --system -q hf_transfer || \
      python3 -m pip install -q --no-input hf_transfer || true
    }
    echo "HF download helpers ready."
  else
    echo "CIRU_INIT_SKIP_MODELS=1 — HF CLI setup skipped"
  fi

# --- Detect docker-mode ------------------------------------------------------
elif command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
  MODE="docker-mode"
  echo "mode: docker-mode"
  echo "pulling pinned image by digest (~9.97 GB, datacenter bandwidth)..."
  docker pull "${IMAGE}@${IMAGE_DIGEST}"
  docker tag "${IMAGE}@${IMAGE_DIGEST}" "${IMAGE}:local-pinned" 2>/dev/null || true
  echo "verifying container reaches the GPU (CIRU INSTALL.md step 2)..."
  docker run --rm --gpus all "${IMAGE}@${IMAGE_DIGEST}" \
    python3 -c 'import torch; p = torch.cuda.get_device_properties(0); print(p.name, f"sm_{p.major}{p.minor}", round(p.total_memory/1024**3, 1), "GiB")'

else
  echo "ERROR: neither a vLLM-enabled pod image nor usable docker detected." >&2
  cat <<'GUIDE'
  Fix one of:
    A) Recreate the EcoHash GPU instance with image:
         vllm/vllm-openai:inkling-2-mini
       (digest sha256:c2dc759f5984f69c1e2418c6af7c26eb756f5ed2a8934c768ae1253645d1449e)
       then re-run this script.
    B) If EcoHash requires platform images only, attach the pinned image via
       docker (nvidia-container-toolkit) inside the pod, or ask EcoHash support
       for a custom-image path.
GUIDE
  exit 3
fi

# --- Persistent caches (warm start ~25-35 s per INSTALL.md) ------------------
mkdir -p "${CACHE_DIR}/flashinfer" "${CACHE_DIR}/triton"
echo "JIT caches at ${CACHE_DIR} (persists on the cloud drive)"

echo "MODE=${MODE}" > "${CIRU_ROOT}/deploy_mode.env"
echo "== setup complete (mode: ${MODE}) =="
