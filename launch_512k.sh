#!/usr/bin/env bash
# =============================================================================
# launch_512k.sh — CIRU Inkling-2-Mini, documented 512K configuration:
#   vision-512k preset: 512K context + Vision (image:4) + DFlash 2 (K=7)
#                       + native tool calling, p16 concurrency.
#
# vLLM flags are byte-identical to CIRU scripts/serve.sh (vision-512k preset).
# Two mode adaptations only:
#   * pod-image mode: serve directly on 0.0.0.0:18753 inside the pod
#     (serve.sh's inner command serves 0.0.0.0:8000 behind a docker -p mapping;
#      without docker we keep the same flags on the public port directly).
#   * auth: when binding 0.0.0.0 we REQUIRE --api-key (vLLM built-in flag) so
#     the public EcoHash endpoint is never unauthenticated.
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/config/ciru_env.sh"
ciru_ensure_dirs
echo "== launch_512k ($(date -u '+%Y-%m-%d %H:%M:%SZ')) =="

DRY_RUN=0
[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=1

# --- Preconditions -----------------------------------------------------------
if [[ $DRY_RUN -eq 0 ]]; then
  [[ -f "$CIRU_REPO_DIR/serve.sh" ]] || { echo "ERROR: CIRU repo not staged at $CIRU_REPO_DIR — run prepare_ciru.sh" >&2; exit 1; }
  [[ -d "$TARGET_MODEL_DIR" && -f "$TARGET_MODEL_DIR/config.json" ]] || { echo "ERROR: target model missing — run download_models.sh" >&2; exit 1; }
  [[ -d "$DFLASH2_DIR" && -f "$DFLASH2_DIR/model.safetensors" ]] || { echo "ERROR: DFlash 2 missing — run download_models.sh" >&2; exit 1; }
fi

# --- API key (never expose unauthenticated) ----------------------------------
if [[ "${REQUIRE_API_KEY}" == "1" ]]; then
  if [[ -z "$CIRU_API_KEY" ]]; then
    if [[ -f "$KEY_FILE" ]] && [[ -s "$KEY_FILE" ]]; then
      CIRU_API_KEY="$(cat "$KEY_FILE")"
    else
      CIRU_API_KEY=$(openssl rand -hex 24 2>/dev/null || python3 -c "import secrets; print(secrets.token_hex(24))")
      mkdir -p "$(dirname "$KEY_FILE")"; printf '%s' "$CIRU_API_KEY" > "$KEY_FILE"; chmod 600 "$KEY_FILE"
      echo "generated API key -> $KEY_FILE"
    fi
  fi
  echo "API key active. Clients send:  Authorization: Bearer <key>"
fi

# --- Mode --------------------------------------------------------------------
source "${CIRU_ROOT}/deploy_mode.env" 2>/dev/null || true
MODE="${MODE:-pod-image}"

LOG_FILE="$LOG_DIR/serve_512k.log"
: > "$LOG_FILE"

if [[ "$MODE" == "docker-mode" ]]; then
  # Stock CIRU path: their scripts/serve.sh handles overlay mounts + env.
  if [[ $DRY_RUN -eq 1 ]]; then
    echo "(dry-run) docker-mode: would exec CIRU scripts/serve.sh --preset vision-512k --host 0.0.0.0 --port $PORT"
    exit 0
  fi
  echo "launching via CIRU scripts/serve.sh (docker-mode), preset vision-512k"
  exec "$CIRU_REPO_DIR/scripts/serve.sh" \
    --preset vision-512k \
    --model "$TARGET_MODEL_DIR" \
    --dflash2 "$DFLASH2_DIR" \
    --host 0.0.0.0 \
    --port "$PORT" \
    --served-name "$SERVED_NAME" \
    --cache-dir "$CACHE_DIR" \
    --name "ciru-inkling2-bw-vision-512k"
fi

# --- pod-image mode ----------------------------------------------------------
VLLM_SITE=$(python3 -c "import vllm, os; print(os.path.dirname(vllm.__file__))" 2>/dev/null || echo '/usr/local/lib/python3.14/dist-packages/vllm')
echo "pod-image mode; vLLM package: ${VLLM_SITE}"

# Overlay must already be bound (prepare_ciru.sh). Fail fast if not.
if [[ $DRY_RUN -eq 0 ]]; then
  for rel in "${OVERLAY_FILES[@]}"; do
    cmp -s "$CIRU_REPO_DIR/overlay/vllm/$rel" "$VLLM_SITE/$rel" || {
      echo "ERROR: overlay not bound or stale: $rel — run prepare_ciru.sh" >&2; exit 1; }
  done
  echo "overlay verified in-tree (20/20 files identical)"
fi

# Exact environment from CIRU Dockerfile + serve.sh
export INKLING_SM120_NVFP4_KV=1
export INKLING_SM120_INT8_LM_HEAD=1
export INKLING_SM120_FP8_ATTN=1
export INKLING_SM120_DFLASH2_INT8=1
export TORCH_CUDA_ARCH_LIST=12.0
export HF_HUB_OFFLINE=1
export VLLM_NO_USAGE_STATS=1

V512K_SPEC_CFG="{\"method\":\"dflash\",\"model\":\"${DFLASH2_DIR}\",\"num_speculative_tokens\":7,\"draft_sample_method\":\"probabilistic\",\"attention_backend\":\"FLASH_ATTN\",\"kv_cache_dtype\":\"bfloat16\"}"

VLLM_ARGS=(
  "$TARGET_MODEL_DIR"
  --host 0.0.0.0                       # serve.sh inner value (0.0.0.0:8000); direct public bind here
  --port "$PORT"                       # serve.sh maps host 18753 -> container 8000; we serve 18753 directly
  --served-model-name "$SERVED_NAME"
  --tensor-parallel-size 1
  --gpu-memory-utilization 0.84
  --max-model-len "$V512K_MAX_LEN"
  --max-num-batched-tokens "$V512K_MAX_BATCHED"
  --max-num-seqs "$V512K_MAX_SEQS"
  --kv-cache-memory-bytes "$V512K_KV_BYTES"
  --kv-cache-dtype fp8
  --limit-mm-per-prompt "$V512K_LIMIT_MM"
  --enable-prefix-caching
  --async-scheduling
  --reasoning-parser inkling
  --enable-auto-tool-choice
  --tool-call-parser inkling
  --kernel-config '{"ir_op_priority":{"rms_norm":["native"],"fused_add_rms_norm":["native"],"rotary_embedding":["native"],"rotary_embedding_query_only":["native"]}}'
  --compilation-config "$V512K_CUDAGRAPH_CFG"
  --speculative-config "$V512K_SPEC_CFG"
)
if [[ "${REQUIRE_API_KEY}" == "1" ]]; then
  VLLM_ARGS+=(--api-key "$CIRU_API_KEY")   # vLLM built-in flag; documented deviation (see DEPLOYMENT_NOTES.md §6)
fi

if [[ $DRY_RUN -eq 1 ]]; then
  echo "(dry-run) overlay check skipped"
  printf 'vllm serve'
  for a in "${VLLM_ARGS[@]}"; do printf ' %q' "$a"; done
  printf '\n'
  exit 0
fi

if [[ $DRY_RUN -eq 0 ]]; then
  echo "starting vLLM (vision-512k) on 0.0.0.0:${PORT} — first boot compiles sm_120 kernels (2-3 min per INSTALL.md)"
  echo "full command: vllm ${VLLM_ARGS[*]}" >> "$LOG_FILE"
  exec vllm serve "${VLLM_ARGS[@]}" >> "$LOG_FILE" 2>&1
fi
