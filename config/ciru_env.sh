#!/usr/bin/env bash
# =============================================================================
# ciru_env.sh — shared configuration for CIRU Inkling-2-Mini on EcoHash
# Part of the CIRU 512K deployment package. Sourced by every other script.
#
# All values below are taken verbatim from the CIRU repository
# (github.com/ciru-ai/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV, commit dff576e,
# "CIRU Blackwell Edition v3") and verified against external registries on
# 2026-12-03. Nothing here is invented; where a value is an override knob it
# is marked OPTIONAL.
# =============================================================================

set -euo pipefail

# -----------------------------------------------------------------------------
# Paths. On EcoHash the recommended layout is a Cloud Drive mounted at
# /workspace (persistent, survives instance termination). Override CIRU_ROOT
# if you mount the drive elsewhere.
# -----------------------------------------------------------------------------
CIRU_ROOT="${CIRU_ROOT:-/workspace/ciru}"
MODEL_ROOT="${MODEL_ROOT:-$CIRU_ROOT/models}"
TARGET_MODEL_DIR="${TARGET_MODEL_DIR:-$MODEL_ROOT/Inkling-2-Mini-CIRU-Blackwell-v3}"
DFLASH2_DIR="${DFLASH2_DIR:-$MODEL_ROOT/Inkling-2-Mini-DFlash2}"
CIRU_REPO_DIR="${CIRU_REPO_DIR:-$CIRU_ROOT/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV}"
DEPLOY_DIR="${DEPLOY_DIR:-$CIRU_ROOT/ciru-deploy}"
LOG_DIR="${LOG_DIR:-$CIRU_ROOT/logs}"
RESULT_DIR="${RESULT_DIR:-$CIRU_ROOT/results}"
KEY_FILE="${KEY_FILE:-$CIRU_ROOT/config/api_key}"
CACHE_DIR="${CACHE_DIR:-$CIRU_ROOT/.cache/ciru-inkling}"   # Triton/FlashInfer JIT cache (serve.sh default: ~/.cache/ciru-inkling)

# -----------------------------------------------------------------------------
# Endpoint. CIRU serve.sh maps host port -> container 8000. In pod-image mode
# (no docker available) we serve directly on $PORT.
# -----------------------------------------------------------------------------
BIND_HOST="${BIND_HOST:-0.0.0.0}"     # EcoHash public service endpoint
PORT="${PORT:-18753}"                 # per project requirement
SERVED_NAME="${SERVED_NAME:-main}"    # serve.sh --served-name default

# -----------------------------------------------------------------------------
# Authentication.
# REQUIRE_API_KEY=1 (default): launch_512k.sh guarantees the API is never
# exposed unauthenticated -- it uses CIRU_API_KEY if set, otherwise generates
# a random key and stores it in $KEY_FILE.
# EcoHash platform note: EcoHash "User Inference" endpoints are fronted by the
# platform and called with `Authorization: Bearer eco_...` against
# https://api.ecohash.com/v1 (model id "<name>:<instance_id>"). A raw GPU
# instance has no such platform proxy documented, hence the vLLM-level key.
# -----------------------------------------------------------------------------
REQUIRE_API_KEY="${REQUIRE_API_KEY:-1}"
CIRU_API_KEY="${CIRU_API_KEY:-}"

# -----------------------------------------------------------------------------
# Artifacts — exact pins from the CIRU repository.
# -----------------------------------------------------------------------------
IMAGE="${VLLM_IMAGE:-vllm/vllm-openai:inkling-2-mini}"
IMAGE_DIGEST="sha256:c2dc759f5984f69c1e2418c6af7c26eb756f5ed2a8934c768ae1253645d1449e"  # verified = Docker Hub tag digest 2026-12-03
HF_BUNDLE="jcbtc/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV"        # pre-quantized NVFP4 bundle (base: thinkingmachines/Inkling-2-Mini rev 6e7c8248)
HF_DFLASH2="incoai/Inkling-2-Mini-DFlash2"                    # DFlash 2 drafter, sha 4f9088ea
CIRU_REPO_URL="https://github.com/ciru-ai/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV"
CIRU_TARBALL_URL="https://codeload.github.com/ciru-ai/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV/tar.gz/refs/heads/main"

# Expected download sizes (HF tree, 2026-12-03): bundle ~18.3 GB total
# (17.6 GB safetensors + 636 MB mtp + 26.2 MB tokenizer + small files);
# DFlash2 ~0.5 GB (model.safetensors 494,983,424 B); Docker image ~9.97 GB
# compressed amd64. Minimum free disk for models: 21 GB.
MIN_MODEL_DISK_GB="${MIN_MODEL_DISK_GB:-21}"

# -----------------------------------------------------------------------------
# vision-512k preset constants — copied verbatim from scripts/serve.sh of the
# CIRU repository. These reproduce the documented 512K configuration exactly.
# -----------------------------------------------------------------------------
V512K_MAX_LEN=524288
V512K_MAX_BATCHED=2048
V512K_MAX_SEQS=16
V512K_KV_BYTES="${V512K_KV_BYTES:-8100000000}"              # OPTIONAL override: serve.sh --kv-bytes (INSTALL.md suggests 7200000000 if compositor steals VRAM)
V512K_LIMIT_MM='{"image":4}'
V512K_CUDAGRAPH_CFG='{"cudagraph_capture_sizes":[1,2,4,8,16,32,64,128]}'
V512K_SPEC_CFG_FMT='{"method":"dflash","model":"%s","num_speculative_tokens":7,"draft_sample_method":"probabilistic","attention_backend":"FLASH_ATTN","kv_cache_dtype":"bfloat16"}'

# The 20 overlay files bound into the vLLM package, in serve.sh order.
OVERLAY_FILES=(
  models/inkling2/nvidia/model.py
  models/inkling2/nvidia/attention.py
  models/inkling2/nvidia/dspark.py
  models/inkling2/nvidia/loop.py
  models/inkling2/nvidia/sconv.py
  models/inkling2/nvidia/ops/gemv.py
  models/inkling2/nvidia/ops/moe_sm120.py
  models/inkling2/nvidia/ops/dspark_sm120.py
  models/inkling2/nvidia/ops/loop_sm120.py
  models/inkling2/nvidia/ops/attention_sm90.py
  models/inkling2/nvidia/ops/nvfp4_kv.py
  models/inkling2/nvidia/ops/sconv.py
  models/inkling2/nvidia/ops/int8_sm120.py
  models/inkling2/nvidia/ops/fp8_sm120.py
  model_executor/models/qwen3_dflash.py
  model_executor/models/qwen3_dflash2.py
  v1/worker/gpu/spec_decode/dflash/utils.py
  v1/worker/gpu/spec_decode/dflash/speculator.py
  v1/attention/backends/flash_attn.py
  v1/attention/backends/flashinfer.py
)

# Files that MUST already exist in the pod's vLLM package (they are the
# Inkling2 base tree the overlay patches onto; if any is missing, the active
# python environment is NOT the CIRU-pinned vLLM build).
OVERLAY_BASE_FILES=(
  models/inkling2/nvidia/configs.py
  models/inkling2/nvidia/quant_config.py
  models/inkling2/nvidia/speculator_config.py
  models/inkling2/nvidia/moe.py
  models/inkling2/nvidia/lora.py
  models/inkling2/nvidia/norm.py
  models/inkling2/nvidia/ops/attention.py
  models/inkling2/nvidia/ops/allreduce.py
)

# -----------------------------------------------------------------------------
# Helpers used by sibling scripts.
# -----------------------------------------------------------------------------
ciru_log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | tee -a "${LOG_DIR:-/tmp}/ciru_deploy.log" >&2; }

ciru_ensure_dirs() {
  mkdir -p "$CIRU_ROOT" "$MODEL_ROOT" "$LOG_DIR" "$RESULT_DIR" \
           "$(dirname "$KEY_FILE")" "$CACHE_DIR/flashinfer" "$CACHE_DIR/triton"
}
