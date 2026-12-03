#!/usr/bin/env bash
# =============================================================================
# init_script_64k.sh — EcoHash instance INIT SCRIPT (paste into the console's
# Init Script field; hard limit 64 KB, this is ~5 KB).
#
# Runs at every pod start BEFORE the startup command (sequence:
# sshSetup -> sshd -> ssh tunnel -> INIT SCRIPT -> startup command).
# Idempotent and guarded: safe on every restart; exits non-zero only if the
# instance genuinely cannot be prepared (EcoHash then skips the startup
# command and stays up so you can inspect via browser terminal/SSH).
#
# Assumes: a Cloud Drive mounted at /workspace (persistent) and the pod image
# vllm/vllm-openai:inkling-2-mini (digest sha256:c2dc759f...).
# =============================================================================
set -uo pipefail
CIRU_ROOT="/workspace/ciru"
DEPLOY="$CIRU_ROOT/ciru-deploy"
REPO_DIR="$CIRU_ROOT/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV"
TARBALL_URL="https://codeload.github.com/ciru-ai/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV/tar.gz/refs/heads/main"
BUNDLE="jcbtc/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV"
DFLASH2="incoai/Inkling-2-Mini-DFlash2"

log() { echo "[ciru-init $(date -u '+%H:%M:%S')] $*"; }
mkdir -p "$CIRU_ROOT" "$CIRU_ROOT/models" "$CIRU_ROOT/logs" "$CIRU_ROOT/results"

# --- 0. Deployment package: upload (cloud drive / Jupyter) or fetch ----------
if [[ ! -f "$DEPLOY/launch_512k.sh" ]]; then
  if [[ -f "/workspace/ciru-deploy-package.tar.gz" ]]; then
    log "unpacking uploaded deployment package"
    mkdir -p "$DEPLOY"
    tar -xzf /workspace/ciru-deploy-package.tar.gz -C "$DEPLOY" --strip-components=1
  elif [[ -f "/workspace/ciru-deploy.tar.gz" ]]; then
    log "unpacking uploaded deployment package"
    mkdir -p "$DEPLOY"
    tar -xzf /workspace/ciru-deploy.tar.gz -C "$DEPLOY" --strip-components=1
  else
    log "NOTE: deployment package not uploaded yet — creating scripts placeholder"
    # The scripts can also be pasted via browser terminal into $DEPLOY.
    # This init script will re-check on next boot.
  fi
fi

# --- 1. CIRU repository (integrity-checked, from bundled tarball or GitHub) --
if [[ ! -f "$REPO_DIR/MANIFEST.sha256" ]]; then
  log "fetching CIRU repository"
  if [[ -f "$DEPLOY/bundle/ciru-repo-main.tar.gz" ]]; then
    tar -xzf "$DEPLOY/bundle/ciru-repo-main.tar.gz" -C "$CIRU_ROOT"
    mv "$CIRU_ROOT/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV-main" "$REPO_DIR"
  else
    curl -fsSL --retry 3 "$TARBALL_URL" | tar -xz -C "$CIRU_ROOT" \
      && mv "$CIRU_ROOT/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV-main" "$REPO_DIR"
  fi
fi
if [[ -f "$REPO_DIR/MANIFEST.sha256" ]]; then
  ( cd "$REPO_DIR" && sha256sum --quiet -c MANIFEST.sha256 && log "CIRU bundle checksums OK" ) \
    || { echo "MANIFEST MISMATCH" >&2; exit 2; }
fi

# --- 2. Pod image sanity: must be the pinned CIRU vLLM build -----------------
if python3 -c "import vllm" >/dev/null 2>&1; then
  VLLM_SITE=$(python3 -c "import vllm, os; print(os.path.dirname(vllm.__file__))")
  if [[ -f "$VLLM_SITE/models/inkling2/nvidia/configs.py" ]]; then
    log "pod image verified: Inkling2 base tree present at $VLLM_SITE"
  else
    log "ERROR: pod is NOT the pinned CIRU image (no Inkling2 tree). Recreate with vllm/vllm-openai:inkling-2-mini"
    exit 3
  fi
else
  log "ERROR: vllm not importable — pod is not the pinned CIRU image"
  exit 3
fi

# --- 3. HF CLI + models (skips anything already on the drive) ----------------
if ! python3 -c "import huggingface_hub" >/dev/null 2>&1; then
  log "installing huggingface-hub CLI"
  python3 -m pip install -q --no-input "huggingface_hub[cli]" hf_transfer \
    || uv pip install --system -q "huggingface_hub[cli]" hf_transfer 2>/dev/null || true
fi
export HF_HUB_ENABLE_HF_TRANSFER=1
unset HF_TOKEN 2>/dev/null || true   # bundle is public; never need a token here

TARGET="$CIRU_ROOT/models/Inkling-2-Mini-CIRU-Blackwell-v3"
DRAFT="$CIRU_ROOT/models/Inkling-2-Mini-DFlash2"
HF_BIN="$(command -v hf || command -v huggingface-cli || true)"
[[ -z "$HF_BIN" ]] && HF_BIN="python3 -m huggingface_hub.commands.huggingface_cli"

if [[ -f "$TARGET/WEIGHTS.sha256" ]] && (cd "$TARGET" && sha256sum --quiet -c WEIGHTS.sha256 >/dev/null 2>&1); then
  log "target bundle already verified on drive"
elif [[ ! -f "$TARGET/config.json" ]]; then
  log "downloading $BUNDLE (~18.3 GB — takes minutes in the datacenter)"
  $HF_BIN download "$BUNDLE" --local-dir "$TARGET" \
    && ( cd "$TARGET" && sha256sum --quiet -c WEIGHTS.sha256 && sha256sum --quiet -c MANIFEST.sha256 && log "bundle verified OK" )
elif [[ -f "$TARGET/WEIGHTS.sha256" ]]; then
  log "re-verifying partial bundle"
  ( cd "$TARGET" && sha256sum --quiet -c WEIGHTS.sha256 ) || {
    log "bundle incomplete — resuming download"
    $HF_BIN download "$BUNDLE" --local-dir "$TARGET"
  }
fi

if [[ ! -f "$DRAFT/model.safetensors" ]]; then
  log "downloading $DFLASH2 (~0.5 GB)"
  $HF_BIN download "$DFLASH2" --local-dir "$DRAFT"
fi

# --- 4. Bind overlay + record mode ------------------------------------------
if [[ -d "$DEPLOY" && -f "$DEPLOY/prepare_ciru.sh" ]]; then
  bash "$DEPLOY/setup_environment.sh" && bash "$DEPLOY/prepare_ciru.sh"
else
  log "deploy scripts missing — overlay binding deferred (upload package or paste scripts, then reboot)"
  exit 0
fi

log "INIT COMPLETE — startup command will launch: bash $DEPLOY/launch_512k.sh"
exit 0
