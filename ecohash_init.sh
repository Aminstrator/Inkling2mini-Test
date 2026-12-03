#!/usr/bin/env bash
# =============================================================================
# ecohash_init.sh — EcoHash GPU-instance INIT SCRIPT
# (paste into the console's Init Script field; PLATFORM LIMIT 64 KB,
#  this file is ~13 KB — the "64k" refers to the platform limit, NOT context)
#
# Platform contract (docs.ecohash.com/gpu-compute/init-scripts, checked
# 2026-12-03):
#   * bash, <= 64 KB, runs to completion BEFORE the startup command at every
#     pod start. Boot order:
#       sshSetup -> sshd -> ssh tunnel -> INIT SCRIPT -> startup command
#   * non-zero exit: failure printed loudly in the pod log, STARTUP COMMAND IS
#     SKIPPED, pod stays up idle with SSH / browser terminal available.
#   * changes under /etc or /usr/local do NOT persist across boots — this
#     script therefore re-does the (cheap, seconds) overlay binding each boot.
#   * apt/pip installs inside the init script are the documented use case.
#
# Split of responsibilities (kept strict):
#   INIT SCRIPT   = everything BEFORE serving: persistent-storage guard,
#                   package staging (pinned GitHub archive), CIRU repo + manifest
#                   check, pod-image sanity, model downloads + checksums,
#                   overlay binding. Writes per-stage markers on success only.
#   STARTUP CMD   = `bash /workspace/ciru/ciru-deploy/launch_512k.sh` — refuses
#                   to run unless this script wrote the READY marker.
#
# Failure semantics requested by the project (all implemented below):
#   missing package / missing scripts  -> die BEFORE any large download
#   /workspace not mounted             -> die before writing anything big
#   HF unreachable                     -> die after 3 probes
#   interrupted download               -> hf download resumes on next run
#   checksum failure                   -> die immediately
#   already-verified artifacts         -> skipped (idempotent, seconds)
# =============================================================================
set -euo pipefail
umask 077

CIRU_ROOT="${CIRU_ROOT:-/workspace/ciru}"
DEPLOY_DIR="${DEPLOY_DIR:-$CIRU_ROOT/ciru-deploy}"
LOG_DIR="${LOG_DIR:-$CIRU_ROOT/logs}"
MODEL_ROOT="${MODEL_ROOT:-$CIRU_ROOT/models}"
STATE_DIR="${STATE_DIR:-$CIRU_ROOT/state}"
TARGET_MODEL_DIR="${TARGET_MODEL_DIR:-$MODEL_ROOT/Inkling-2-Mini-CIRU-Blackwell-v3}"
DFLASH2_DIR="${DFLASH2_DIR:-$MODEL_ROOT/Inkling-2-Mini-DFlash2}"
CIRU_REPO_DIR="${CIRU_REPO_DIR:-$CIRU_ROOT/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV}"

PKG_REPO="Aminstrator/Inkling2mini-Test"
PKG_COMMIT="${PKG_COMMIT-9ab7087cf5e6c054fa84fe533bed9133a3c4fd4c}"
PKG_SHA256="${PKG_SHA256-63ad188bf47143dcc0e2957e19b1af7a3ce1fff084fe67690cd06e9f869089f1}"
PKG_FALLBACK="${PKG_FALLBACK:-/workspace/ciru-deploy-package.tar.gz}"
PKG_FALLBACK_SHA256="${PKG_FALLBACK_SHA256:-}"
CIRU_REPO_URL="https://github.com/ciru-ai/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV"
CIRU_REPO_COMMIT="dff576e1fe1e609866fb21d6f1c1e2e276e3485f"
HF_BUNDLE="jcbtc/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV"
HF_DFLASH2="incoai/Inkling-2-Mini-DFlash2"
DFLASH2_SIZE_BYTES=494983424
MIN_FREE_GB="${CIRU_MIN_FREE_GB:-25}"   # models 19 GB + caches/logs/results headroom on the drive
REQUIRED_SCRIPTS=(launch_512k.sh config/ciru_env.sh preflight_check.sh setup_environment.sh download_models.sh prepare_ciru.sh verify_server.sh benchmark_512k.sh)
OVERLAY_FILES=(
  models/inkling2/nvidia/model.py models/inkling2/nvidia/attention.py
  models/inkling2/nvidia/dspark.py models/inkling2/nvidia/loop.py
  models/inkling2/nvidia/sconv.py models/inkling2/nvidia/ops/gemv.py
  models/inkling2/nvidia/ops/moe_sm120.py models/inkling2/nvidia/ops/dspark_sm120.py
  models/inkling2/nvidia/ops/loop_sm120.py models/inkling2/nvidia/ops/attention_sm90.py
  models/inkling2/nvidia/ops/nvfp4_kv.py models/inkling2/nvidia/ops/sconv.py
  models/inkling2/nvidia/ops/int8_sm120.py models/inkling2/nvidia/ops/fp8_sm120.py
  model_executor/models/qwen3_dflash.py model_executor/models/qwen3_dflash2.py
  v1/worker/gpu/spec_decode/dflash/utils.py v1/worker/gpu/spec_decode/dflash/speculator.py
  v1/attention/backends/flash_attn.py v1/attention/backends/flashinfer.py
)

log()  { printf '[ciru-init %s] %s\n' "$(date -u '+%H:%M:%S')" "$*"; }
die()  { printf '[ciru-init FATAL] %s\n' "$*" >&2; exit 1; }
trap 'die "init failed at line $LINENO (set -e)"' ERR

# --- 0. Persistent storage guard: BEFORE writing anything big ----------------
log "checking persistent storage"
WS="${CIRU_MOUNT_TARGET:-/workspace}"          # override is FOR SANDBOX TESTS ONLY
if [[ "$WS" != "/workspace" && "${CIRU_INIT_TEST:-0}" != "1" ]]; then
  die "CIRU_MOUNT_TARGET override is only allowed with CIRU_INIT_TEST=1 (sandbox testing)"
fi
if ! findmnt -rn "$WS" >/dev/null 2>&1 && ! grep -qs " ${WS} " /proc/mounts; then
  die "$WS is NOT a mount point. Attach a Cloud Drive (fixed tiers: 50/100/200/300/400/500 GB, 50 GB ~= \$5/mo) and mount it at /workspace. Refusing to download ~19 GB into ephemeral container storage."
fi
mkdir -p "$CIRU_ROOT" "$LOG_DIR" "$STATE_DIR" "$CIRU_ROOT/tmp"
avail_gb=$(df -BG --output=avail "$CIRU_ROOT" | tail -1 | tr -dc '0-9')
[[ "${avail_gb:-0}" -ge "$MIN_FREE_GB" ]] || die "only ${avail_gb:-0} GB free on /workspace, need >= ${MIN_FREE_GB} GB (models ~19 GB + caches). Use a bigger drive tier."
INIT_LOG="$LOG_DIR/init.log"
exec > >(tee -a "$INIT_LOG") 2>&1
log "/workspace ok (${avail_gb} GB free). Full log: $INIT_LOG"

mark()     { mkdir -p "$STATE_DIR"; printf '%s\n' "$2" > "$STATE_DIR/$1"; }
marked()   { [[ -f "$STATE_DIR/$1" ]]; }
vllm_site(){ python3 -c "import vllm, os; print(os.path.dirname(vllm.__file__))" 2>/dev/null; }

# --- 1. Idempotency fast path -----------------------------------------------
if marked ready && [[ "$(cat "$STATE_DIR/ready")" == "$PKG_COMMIT" ]] \
   && [[ -f "$DEPLOY_DIR/launch_512k.sh" ]] \
   && [[ -f "$TARGET_MODEL_DIR/config.json" ]] \
   && [[ -f "$DFLASH2_DIR/model.safetensors" ]]; then
  overlay_ok=1
  vs="$(vllm_site)" || vs=""
  if [[ -n "$vs" ]]; then
    for rel in "${OVERLAY_FILES[@]}"; do
      cmp -s "$CIRU_REPO_DIR/overlay/vllm/$rel" "$vs/$rel" || { overlay_ok=0; break; }
    done
  else overlay_ok=0; fi
  if [[ "$overlay_ok" -eq 1 ]]; then
    log "already fully prepared for commit ${PKG_COMMIT:0:12} — nothing to do (fast path)"
    exit 0
  fi
  log "ready marker present but verification failed — re-running full preparation"
fi

# --- 2. Deployment package: pinned GitHub archive, verified ------------------
log "staging deployment package"
if [[ ! -f "$DEPLOY_DIR/launch_512k.sh" ]] || ! marked pkg_ok; then
  TD="$CIRU_ROOT/tmp/pkg.$$"; mkdir -p "$TD"
  if [[ -n "$PKG_COMMIT" && "$PKG_COMMIT" != __*__ && -n "$PKG_SHA256" && "$PKG_SHA256" != __*__ ]]; then
    # PRIMARY: pinned commit archive of this repository (needs the repo public)
    URL="https://codeload.github.com/${PKG_REPO}/tar.gz/${PKG_COMMIT}"
    log "downloading pinned package archive: $URL"
    curl -fsSL --retry 3 -o "$TD/pkg.tar.gz" "$URL" || die "cannot download package archive $URL (is the repo public?)"
    echo "$PKG_SHA256  $TD/pkg.tar.gz" | sha256sum -c - >/dev/null \
      || die "pinned archive SHA-256 mismatch — refusing to execute unverified code (re-run pin_package.py if the package changed)"
    log "pinned archive SHA-256 verified"
  elif [[ -f "$PKG_FALLBACK" ]]; then
    # FALLBACK: manually uploaded package tarball (package.sh output)
    log "using manually uploaded package tarball: $PKG_FALLBACK"
    if [[ -n "$PKG_FALLBACK_SHA256" ]]; then
      echo "$PKG_FALLBACK_SHA256  $PKG_FALLBACK" | sha256sum -c - >/dev/null \
        || die "fallback tarball SHA-256 mismatch — refusing to execute unverified code"
      log "fallback tarball SHA-256 verified"
    else
      log "WARNING: PKG_FALLBACK_SHA256 unset — proceeding WITHOUT integrity check (not recommended)"
    fi
    cp "$PKG_FALLBACK" "$TD/pkg.tar.gz"
  else
    die "no package source: PKG_COMMIT unset AND $PKG_FALLBACK missing. Make ${PKG_REPO} public (preferred) or upload package.sh's tarball to $PKG_FALLBACK."
  fi
  tar -xzf "$TD/pkg.tar.gz" -C "$TD"
  SRC_DIR="$(find "$TD" -type d -name 'ciru-deploy' | head -1 || true)"
  [[ -z "$SRC_DIR" ]] && SRC_DIR="$(dirname "$(find "$TD" -name 'launch_512k.sh' | head -1)")"
  [[ -f "$SRC_DIR/launch_512k.sh" ]] || die "extracted package has no launch_512k.sh — wrong archive?"
  rm -rf "$DEPLOY_DIR"; mkdir -p "$CIRU_ROOT"; cp -a "$SRC_DIR/." "$DEPLOY_DIR/"
  rm -rf "$TD"
fi
log "checking required scripts BEFORE any model download"
for s in "${REQUIRED_SCRIPTS[@]}"; do
  [[ -f "$DEPLOY_DIR/$s" ]] || die "deployment package incomplete: missing $s — fix the package source before downloading models"
done
mark pkg_ok "$PKG_COMMIT"
log "deployment package staged + verified ($DEPLOY_DIR)"

# --- 3. CIRU repository (integrity-checked) ----------------------------------
if [[ ! -f "$CIRU_REPO_DIR/MANIFEST.sha256" ]] || ! marked repo_ok; then
  if [[ -f "$DEPLOY_DIR/bundle/ciru-repo-main.tar.gz" ]]; then
    TD="$CIRU_ROOT/tmp/repo.$$"; mkdir -p "$TD"
    tar -xzf "$DEPLOY_DIR/bundle/ciru-repo-main.tar.gz" -C "$TD"
    rm -rf "$CIRU_REPO_DIR"
    mv "$TD/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV-main" "$CIRU_REPO_DIR"
    rm -rf "$TD"
  else
    log "bundled CIRU repo tarball missing — fetching pinned upstream commit"
    curl -fsSL --retry 3 "https://codeload.github.com/ciru-ai/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV/tar.gz/${CIRU_REPO_COMMIT}" \
      | tar -xz -C "$CIRU_ROOT/tmp"
    rm -rf "$CIRU_REPO_DIR"
    mv "$CIRU_ROOT/tmp/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV-${CIRU_REPO_COMMIT:0:7}" "$CIRU_REPO_DIR" \
      || mv "$CIRU_ROOT/tmp/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV-main" "$CIRU_REPO_DIR"
  fi
  ( cd "$CIRU_REPO_DIR" && sha256sum --quiet -c MANIFEST.sha256 ) || die "CIRU repo MANIFEST.sha256 mismatch — corrupted upstream snapshot"
  mark repo_ok "$CIRU_REPO_COMMIT"
fi
log "CIRU repo staged + manifest verified ($CIRU_REPO_DIR)"

# --- 4. Pod-image sanity: must be the pinned CIRU vLLM build -----------------
if ! python3 -c "import vllm" >/dev/null 2>&1; then
  die "vllm not importable — pod is NOT running the pinned CIRU image. Launch with image ghcr.io/aminstrator/inkling2-ecohash-ssh:c2dc759f-ssh (or vllm/vllm-openai:inkling-2-mini, digest sha256:c2dc759f...1449e)."
fi
VLLM_SITE="$(vllm_site)" || die "cannot locate vLLM site-packages"
for rel in models/inkling2/nvidia/configs.py models/inkling2/nvidia/quant_config.py models/inkling2/nvidia/speculator_config.py models/inkling2/nvidia/moe.py models/inkling2/nvidia/lora.py models/inkling2/nvidia/norm.py models/inkling2/nvidia/ops/attention.py models/inkling2/nvidia/ops/allreduce.py; do
  [[ -f "$VLLM_SITE/$rel" ]] || die "CIRU base file missing in this vLLM: $rel — pod is NOT the pinned CIRU image (wrong image or overlay/ENGINE MISMATCH)"
done
log "pod image verified: Inkling2 base tree present (8/8 anchors), vLLM at $VLLM_SITE"

# --- 5. Models on the persistent drive (resume-safe, checksum-gated) ---------
if [[ "${CIRU_INIT_SKIP_MODELS:-0}" != "1" ]]; then   # test/CI knob only
  # 5a. HF connectivity probe — fail fast, 3 tries
  hf_ok=""
  for i in 1 2 3; do
    code=$(curl -s -o /dev/null -m 15 -w '%{http_code}' "https://huggingface.co/api/models/${HF_DFLASH2}" || true)
    if [[ "$code" == "200" ]]; then hf_ok=1; break; fi
    log "HF probe try $i: HTTP ${code:-none}; retrying"
    sleep 5
  done
  [[ -n "$hf_ok" ]] || die "Hugging Face unreachable (last HTTP ${code:-none}) — check instance network; downloads NOT attempted."

  # 5b. HF CLI
  if ! command -v hf >/dev/null 2>&1 && ! python3 -c "import huggingface_hub" >/dev/null 2>&1; then
    log "installing huggingface-hub CLI"
    python3 -m pip install -q --no-input "huggingface_hub[cli]" hf_transfer
  fi
  HF_BIN="$(command -v hf || command -v huggingface-cli || true)"
  [[ -z "$HF_BIN" ]] && HF_BIN="python3 -m huggingface_hub.commands.huggingface_cli"
  export HF_HUB_ENABLE_HF_TRANSFER=1
  unset HF_TOKEN 2>/dev/null || true   # both repos are public; never need a token here

  # 5c. Target bundle (~18.3 GB): download if unverified; resume on re-run
  if [[ -f "$TARGET_MODEL_DIR/WEIGHTS.sha256" ]] && (cd "$TARGET_MODEL_DIR" && sha256sum --quiet -c WEIGHTS.sha256 >/dev/null 2>&1); then
    log "target bundle already verified — skip download"
  else
    log "downloading $HF_BUNDLE -> $TARGET_MODEL_DIR (~18.3 GB, minutes at DC bandwidth; resumes if interrupted)"
    "$HF_BIN" download "$HF_BUNDLE" --local-dir "$TARGET_MODEL_DIR" || die "bundle download failed (interrupted? re-run init — hf resumes)"
    ( cd "$TARGET_MODEL_DIR" && sha256sum --quiet -c WEIGHTS.sha256 && sha256sum --quiet -c MANIFEST.sha256 ) \
      || die "bundle checksum verification FAILED — deleting partial state; re-run init to re-download"
    rm -rf "$TARGET_MODEL_DIR/.cache"   # hf metadata no longer needed once verified
    log "bundle verified OK"
  fi
  mark models_ok "$TARGET_MODEL_DIR"

  # 5d. DFlash 2 drafter (~0.5 GB): size gate + recorded sha256
  if [[ -f "$DFLASH2_DIR/model.safetensors" ]] && marked dflash2_ok; then
    want=$(cat "$STATE_DIR/dflash2_ok")
    have=$(sha256sum "$DFLASH2_DIR/model.safetensors" | cut -d' ' -f1)
    [[ "$have" == "$want" ]] || { log "drafter hash changed — re-downloading"; rm -rf "$DFLASH2_DIR"; }
  fi
  if [[ ! -f "$DFLASH2_DIR/model.safetensors" ]]; then
    log "downloading $HF_DFLASH2 -> $DFLASH2_DIR (~0.5 GB)"
    "$HF_BIN" download "$HF_DFLASH2" --local-dir "$DFLASH2_DIR" || die "drafter download failed (re-run init to resume)"
  fi
  got_bytes=$(stat -c%s "$DFLASH2_DIR/model.safetensors")
  [[ "$got_bytes" -eq "$DFLASH2_SIZE_BYTES" ]] || die "drafter model.safetensors is $got_bytes bytes, expected $DFLASH2_SIZE_BYTES — refusing to use a mismatched drafter"
  [[ -f "$DFLASH2_DIR/config.json" ]] || die "drafter config.json missing"
  dsha=$(sha256sum "$DFLASH2_DIR/model.safetensors" | cut -d' ' -f1)
  mark dflash2_ok "$dsha"
  log "drafter verified: ${got_bytes} bytes, sha256 ${dsha:0:16}..."
else
  log "CIRU_INIT_SKIP_MODELS=1 — skipping model downloads (sandbox/CI testing only)"
  [[ -f "$TARGET_MODEL_DIR/config.json" ]] || mkdir -p "$TARGET_MODEL_DIR"
  [[ -f "$DFLASH2_DIR/model.safetensors" ]] || mkdir -p "$DFLASH2_DIR"
fi

# --- 6. Overlay binding + mode + ready marker --------------------------------
log "running setup_environment.sh (mode detection)"
( cd "$DEPLOY_DIR" && bash setup_environment.sh )
log "running prepare_ciru.sh (overlay bind + import smoke test)"
( cd "$DEPLOY_DIR" && bash prepare_ciru.sh )
vs="$(vllm_site)"
for rel in "${OVERLAY_FILES[@]}"; do
  cmp -s "$CIRU_REPO_DIR/overlay/vllm/$rel" "$vs/$rel" || die "overlay not bound after prepare_ciru.sh: $rel"
done
mark overlay_ok "$VLLM_SITE"
mark ready "$PKG_COMMIT"
log "INIT COMPLETE — safe to run the startup command: bash $DEPLOY_DIR/launch_512k.sh"
exit 0
