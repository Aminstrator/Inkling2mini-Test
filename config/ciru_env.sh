#!/usr/bin/env bash
# =============================================================================
# ciru_env.sh — shared configuration for CIRU Inkling-2-Mini on EcoHash
# Part of the CIRU 512K deployment package. Sourced by every other script.
#
# All engine/model values are taken verbatim from the CIRU repository
# (github.com/ciru-ai/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV, commit dff576e,
# "CIRU Blackwell Edition v3") and were verified against external registries
# on 2026-12-03. EcoHash platform values are from docs.ecohash.com and
# docs.ecohash.com/api-reference (GPU instances, storage, init scripts,
# container images), checked 2026-12-03. Nothing here is invented; where a
# value is an override knob it is marked OPTIONAL.
# =============================================================================

set -euo pipefail

# -----------------------------------------------------------------------------
# Paths. On EcoHash a Cloud Drive must be mounted at /workspace (persistent,
# survives instance termination and recreation; container FS is ephemeral).
# Override CIRU_ROOT if you mount the drive elsewhere.
# NOTE: on whole-node instances EcoHash exposes an EPHEMERAL scratch at
# /workspace — a Cloud Drive mounted there takes precedence and is what we
# require (see ecohash_init.sh's mount guard).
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
STATE_DIR="${STATE_DIR:-$CIRU_ROOT/state}"                 # stage markers written ONLY after successful verification

# -----------------------------------------------------------------------------
# Deployment package source (used by ecohash_init.sh).
#
#   PRIMARY  : pinned GitHub commit archive of this repository (Aminstrator/
#              Inkling2mini-Test). REQUIRES THE REPOSITORY TO BE PUBLIC
#              (codeload is unauthenticated). If you keep the repo private,
#              use the fallback tarball or attach a public mirror.
#   FALLBACK : a manually uploaded tarball at $PKG_FALLBACK (package.sh
#              output). Its SHA-256 must match PKG_FALLBACK_SHA256.
#
# PKG_COMMIT + PKG_SHA256 are pinned in the audit commit and must be updated
# TOGETHER when the package changes (sandbox-tools/pin_package.py prints the
# exact constants). This keeps bootstrap reproducible: no manual uploads.
# -----------------------------------------------------------------------------
PKG_REPO="Aminstrator/Inkling2mini-Test"
PKG_COMMIT="${PKG_COMMIT-9ab7087cf5e6c054fa84fe533bed9133a3c4fd4c}"
PKG_SHA256="${PKG_SHA256-63ad188bf47143dcc0e2957e19b1af7a3ce1fff084fe67690cd06e9f869089f1}"
PKG_URL="https://codeload.github.com/${PKG_REPO}/tar.gz/${PKG_COMMIT}"
PKG_FALLBACK="${PKG_FALLBACK:-/workspace/ciru-deploy-package.tar.gz}"
PKG_FALLBACK_SHA256="${PKG_FALLBACK_SHA256:-}"
REQUIRED_SCRIPTS=(launch_512k.sh config/ciru_env.sh preflight_check.sh setup_environment.sh download_models.sh prepare_ciru.sh verify_server.sh benchmark_512k.sh)

# -----------------------------------------------------------------------------
# Endpoint + EcoHash networking (verified against docs 2026-12-03).
#
#   * Raw GPU instances expose ONE container port through the platform proxy:
#       https://api.ecohash.com/gpu-instances/{id}/service/
#     (or /gpu-instances/{service_alias}/service/), backed by the
#     `service_port` launch field (set it to 18753) — docs.ecohash.com/
#     api-reference/gpu-instances. The console equivalent is the
#     "Expose a public service URL" checkbox on the launch form.
#   * The proxy is AUTHENTICATED WITH THE PLATFORM KEY
#     (`Authorization: Bearer eco_...`, same key as the compute API).
#   * Whether the proxy forwards the client's Authorization header verbatim
#     to the container is NOT documented -> decided by a 4-case live test at
#     first boot (see DEPLOYMENT_NOTES.md §6b). Until then we keep vLLM's own
#     --api-key ENABLED: worst case requests through the proxy 401 until the
#     header behaviour is confirmed and REQUIRE_API_KEY adjusted once.
#   * There is NO documented direct public host:port path to a raw GPU
#     instance — the container port is reachable only through the
#     authenticated proxy or your own SSH tunnel. No unauthenticated bypass.
# -----------------------------------------------------------------------------
BIND_HOST="${BIND_HOST:-0.0.0.0}"     # service proxy requires 0.0.0.0, not 127.0.0.1 (docs: container-images)
PORT="${PORT:-18753}"                 # per project requirement; set service_port=18753 at launch
SERVED_NAME="${SERVED_NAME:-main}"    # serve.sh --served-name default
ECOHASH_SERVICE_URL_TMPL='https://api.ecohash.com/gpu-instances/{INSTANCE_ID}/service/'

# -----------------------------------------------------------------------------
# Authentication.
# REQUIRE_API_KEY=1 (default): launch_512k.sh guarantees the API is never
# exposed unauthenticated — it uses CIRU_API_KEY if set, otherwise generates
# a random key and stores it in $KEY_FILE. Only turn this off AFTER the live
# header test proves the platform proxy fronts the endpoint with eco_ auth
# (a documented, acceptable security model — never run a bare 0.0.0.0 server).
# -----------------------------------------------------------------------------
REQUIRE_API_KEY="${REQUIRE_API_KEY:-1}"
CIRU_API_KEY="${CIRU_API_KEY:-}"

# -----------------------------------------------------------------------------
# Artifacts — exact pins from the CIRU repository.
# -----------------------------------------------------------------------------
IMAGE="${VLLM_IMAGE:-vllm/vllm-openai:inkling-2-mini}"
IMAGE_DIGEST="sha256:c2dc759f5984f69c1e2418c6af7c26eb756f5ed2a8934c768ae1253645d1449e"  # verified = Docker Hub tag digest 2026-12-03
# Derived SSH image (see Dockerfile.ecohash-ssh + .github/workflows/build-ssh-image.yml):
# identical layer chain + openssh-server + dispatch entrypoint. Built by
# GitHub Actions from the pinned digest above.
SSH_IMAGE="${SSH_IMAGE:-ghcr.io/aminstrator/inkling2-ecohash-ssh:c2dc759f-ssh}"
HF_BUNDLE="jcbtc/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV"        # pre-quantized NVFP4 bundle (base: thinkingmachines/Inkling-2-Mini rev 6e7c8248)
HF_DFLASH2="incoai/Inkling-2-Mini-DFlash2"                    # DFlash 2 drafter
CIRU_REPO_URL="https://github.com/ciru-ai/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV"
CIRU_REPO_COMMIT="dff576e1fe1e609866fb21d6f1c1e2e276e3485f"   # full sha of the pinned reference commit
CIRU_TARBALL_URL="https://codeload.github.com/ciru-ai/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV/tar.gz/${CIRU_REPO_COMMIT}"

# Expected sizes (HF tree, verified 2026-12-03): bundle ~18.3 GB total
# (17.6 GB safetensors + 636 MB mtp + 26.2 MB tokenizer + small files);
# DFlash2 model.safetensors = 494,983,424 bytes (HF API, blobs=true).
# Docker image ~9.97 GB compressed amd64. Minimum free disk for models: 21 GB.
MIN_MODEL_DISK_GB="${MIN_MODEL_DISK_GB:-21}"
DFLASH2_SIZE_BYTES="${DFLASH2_SIZE_BYTES:-494983424}"

# EcoHash Cloud Drives come in FIXED tiers only: size_gb ∈ {50,100,200,300,400,500}
# (docs.ecohash.com/api-reference/storage; billing daily per GB, ≈$0.10/GB·mo
# => 50 GB ≈ $5/month). A custom 30 GB volume is NOT selectable.
CLOUD_DRIVE_SIZES=(50 100 200 300 400 500)
CLOUD_DRIVE_RECOMMEND_GB=50

# -----------------------------------------------------------------------------
# vision-512k preset constants — copied verbatim from scripts/serve.sh of the
# CIRU repository (commit dff576e). These reproduce the documented 512K
# configuration exactly. The full flag-by-flag audit lives in
# LAUNCH_FLAG_AUDIT.md.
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
           "$(dirname "$KEY_FILE")" "$CACHE_DIR/flashinfer" "$CACHE_DIR/triton" "$STATE_DIR"
}

ciru_mark() { mkdir -p "$STATE_DIR"; printf '%s\n' "$2" > "$STATE_DIR/$1"; }   # ciru_mark <marker> <detail>
ciru_marked() { [[ -f "$STATE_DIR/$1" ]]; }
