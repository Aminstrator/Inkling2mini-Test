#!/usr/bin/env bash
# =============================================================================
# ecohash-entrypoint.sh — derived-image entrypoint (installed by
# Dockerfile.ecohash-ssh on top of the pinned CIRU engine image).
#
# Goals:
#   1. Preserve the upstream image's default behaviour exactly:
#      the pinned image has ENTRYPOINT ["vllm","serve"] and no CMD, so
#      `docker run IMAGE /models/target ...` runs `vllm serve /models/target ...`
#      (this is what CIRU's scripts/serve.sh relies on in docker-mode).
#   2. Let a platform boot command run directly instead. EcoHash's
#      "startup command ... overrides the image's command" (docs) — e.g.
#      `bash /workspace/ciru/ciru-deploy/launch_512k.sh` or `sleep infinity`.
#      With the upstream entrypoint that string would be fed to `vllm serve`
#      as arguments and break. Dispatch rule below fixes that without
#      removing upstream behaviour.
#
# Dispatch rule:
#   first arg is a path or a flag  -> exec vllm serve "$@"   (upstream)
#   otherwise (bash, sleep, sh…)   -> exec "$@"              (platform boot)
#
# Optional: ECOHASH_SSH_AUTOSTART=1 starts sshd before dispatching. EcoHash's
# own boot sequence (sshSetup -> sshd -> tunnel) normally does this; the env
# knob is a belt-and-braces fallback for other runtimes.
# =============================================================================
set -euo pipefail

if [[ "${ECOHASH_SSH_AUTOSTART:-0}" == "1" && -x /usr/sbin/sshd ]]; then
  mkdir -p /run/sshd 2>/dev/null || true
  /usr/sbin/sshd || echo "[ecohash-entrypoint] sshd failed to start (continuing)" >&2
fi

case "${1:-}" in
  /*|-*|"") exec vllm serve "$@" ;;
  *)        exec "$@" ;;
esac
