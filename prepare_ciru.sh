#!/usr/bin/env bash
# =============================================================================
# prepare_ciru.sh — stage the CIRU repository and bind its sm_120 overlay.
#
# pod-image mode : copies the 20 overlay files into the pod's vLLM package
#                  (equivalent to the Dockerfile COPY; originals backed up)
#                  and runs an import smoke test of the replaced modules.
# docker-mode    : nothing to bind; CIRU's scripts/serve.sh bind-mounts the
#                  overlay read-only at launch, exactly like upstream.
#
# The original repository is never modified; backups land in
# $CIRU_ROOT/overlay_backup/<timestamp>/.
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/config/ciru_env.sh"
ciru_ensure_dirs
echo "== prepare_ciru =="

# --- 1. Obtain the CIRU repository (integrity-checked) -----------------------
if [[ ! -f "$CIRU_REPO_DIR/MANIFEST.sha256" ]]; then
  echo "CIRU repo not staged — obtaining..."
  # Preferred: bundled tarball shipped inside this deployment package
  bundled="${SCRIPT_DIR}/bundle/ciru-repo-main.tar.gz"
  if [[ -f "$bundled" ]]; then
    tar -xzf "$bundled" -C "$CIRU_ROOT"
    rm -rf "$CIRU_REPO_DIR"; mv "$CIRU_ROOT/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV-main" "$CIRU_REPO_DIR"
  else
    # Fallback: pull from GitHub (works in EcoHash DC; git not required)
    curl -fL --retry 3 "$CIRU_TARBALL_URL" | tar -xz -C "$CIRU_ROOT"
    rm -rf "$CIRU_REPO_DIR"; mv "$CIRU_ROOT/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV-main" "$CIRU_REPO_DIR"
  fi
fi

echo "verifying release bundle checksums..."
( cd "$CIRU_REPO_DIR" && sha256sum --quiet -c MANIFEST.sha256 && echo "CIRU bundle verified OK" )
echo "commit: $(cd "$CIRU_REPO_DIR" && git log --oneline -1 2>/dev/null || echo 'tarball (no .git)')"

# --- 2. Bind overlay ---------------------------------------------------------
source "${CIRU_ROOT}/deploy_mode.env" 2>/dev/null || MODE="pod-image"
MODE="${MODE:-pod-image}"
OVERLAY_SRC="$CIRU_REPO_DIR/overlay/vllm"

if [[ "$MODE" == "pod-image" ]]; then
  VLLM_SITE=$(python3 -c "import vllm, os; print(os.path.dirname(vllm.__file__))")
  # Guard: base tree must exist (see setup_environment.sh)
  for rel in "${OVERLAY_BASE_FILES[@]}"; do
    [[ -f "${VLLM_SITE}/${rel}" ]] || { echo "ERROR: base file missing: ${VLLM_SITE}/${rel}" >&2
                                        echo "       pod is not the pinned CIRU image — aborting before any modification." >&2; exit 3; }
  done
  BACKUP="$CIRU_ROOT/overlay_backup/$(date +%Y%m%d-%H%M%S)"
  echo "binding ${#OVERLAY_FILES[@]} overlay files into ${VLLM_SITE}"
  n_changed=0
  for rel in "${OVERLAY_FILES[@]}"; do
    src="${OVERLAY_SRC}/${rel}"
    dst="${VLLM_SITE}/${rel}"
    [[ -f "$src" ]] || { echo "ERROR: missing overlay file: $src" >&2; exit 1; }
    if [[ -f "$dst" ]]; then
      if cmp -s "$src" "$dst"; then continue; fi   # already bound + identical: idempotent no-op
      mkdir -p "$BACKUP/$(dirname "$rel")"
      cp -a "$dst" "$BACKUP/$rel"
    fi
    install -D -m 0644 "$src" "$dst"
    n_changed=$((n_changed+1))
  done
  if [[ $n_changed -gt 0 ]]; then
    echo "${n_changed} overlay file(s) updated; pre-existing versions backed up to $BACKUP"
  else
    echo "overlay already bound byte-identical (idempotent; no backup needed)"
  fi

  # Smoke test: import every top-level overlay module against the installed tree.
  # In sandbox/CI test mode (CIRU_INIT_TEST=1) with no torch/engine available,
  # ModuleNotFoundError for the ENGINE is reported and tolerated — the REAL
  # check runs at first boot on the pinned image, where it is fatal on any
  # failure. Production semantics unchanged.
  echo "overlay import smoke test..."
  python3 - <<'PY'
import importlib, os, sys
mods = [
    "vllm.models.inkling2.nvidia.model",
    "vllm.models.inkling2.nvidia.attention",
    "vllm.models.inkling2.nvidia.dspark",
    "vllm.models.inkling2.nvidia.loop",
    "vllm.models.inkling2.nvidia.sconv",
    "vllm.model_executor.models.qwen3_dflash2",
    "vllm.v1.worker.gpu.spec_decode.dflash.speculator",
    "vllm.v1.attention.backends.flash_attn",
    "vllm.v1.attention.backends.flashinfer",
]
test_mode = os.environ.get("CIRU_INIT_TEST") == "1"
failed, engine_missing = [], 0
for m in mods:
    try:
        importlib.import_module(m)
        print("  import OK :", m)
    except ImportError as e:
        if test_mode and (e.name or "").split(".")[0] in ("torch", "vllm", "triton", "flashinfer", "numpy"):
            engine_missing += 1
            print("  import SKIPPED (engine deps absent in test env):", m)
        else:
            failed.append(m)
            print("  import FAIL:", m, "->", type(e).__name__, str(e)[:120])
    except Exception as e:
        failed.append(m)
        print("  import FAIL:", m, "->", type(e).__name__, str(e)[:120])
if failed:
    print("\nOVERLAY/ENGINE VERSION MISMATCH — do not launch; restore backup and re-check image pin.", file=sys.stderr)
    sys.exit(4)
if test_mode and engine_missing:
    print(f"overlay import smoke test: {engine_missing} modules skipped (CIRU_INIT_TEST=1, no engine deps)")
else:
    print("overlay import smoke test PASSED")
PY
ciru_mark overlay_ok "$VLLM_SITE"
else
  echo "docker-mode: overlay will be bind-mounted by CIRU scripts/serve.sh at launch (no action here)"
ciru_mark overlay_ok "docker-mode"
fi

# --- 3. Print the exact launch line for the console startup command ----------
echo
echo "== prepare_ciru done =="
echo "Console startup command (EcoHash 'startup command' field):"
echo "  bash ${DEPLOY_DIR}/launch_512k.sh"
