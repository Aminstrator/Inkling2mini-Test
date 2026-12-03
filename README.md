# CIRU Inkling-2-Mini · EcoHash RTX PRO 6000 — 512K Deployment Package

Autonomous deployment package for **CIRU Blackwell Edition v3** of
**Inkling-2-Mini** (512K context · Vision `image:4` · DFlash 2 K=7 · NVFP4
stack · native tool calling) on an **EcoHash RTX PRO 6000 96 GB** instance,
API on **`0.0.0.0:18753`**.

Everything here is derived from the real CIRU repository
(`github.com/ciru-ai/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV`, commit `dff576e`,
all 30 files SHA-256-verified against its `MANIFEST.sha256`) and from live
checks of EcoHash documentation, Docker Hub, and Hugging Face performed on
**2026-12-03**. The engine-command audit is in
[LAUNCH_FLAG_AUDIT.md](LAUNCH_FLAG_AUDIT.md); facts vs. assumptions are
separated in [DEPLOYMENT_NOTES.md](DEPLOYMENT_NOTES.md); the phase-by-phase
history is in [REPORT.md](REPORT.md).

## What the documented 512K configuration is (from CIRU `scripts/serve.sh`)

| Preset `vision-512k` | Value |
|---|---|
| Context | `--max-model-len 524288` (532,982 KV tokens with prefix cache) |
| Vision | `--limit-mm-per-prompt '{"image":4}'` |
| DFlash 2 | `--speculative-config {"method":"dflash","num_speculative_tokens":7,"draft_sample_method":"probabilistic","attention_backend":"FLASH_ATTN","kv_cache_dtype":"bfloat16"}` |
| Tools | `--reasoning-parser inkling --enable-auto-tool-choice --tool-call-parser inkling` |
| KV | `--kv-cache-memory-bytes 8100000000 --kv-cache-dtype fp8` |
| Scheduling | `--max-num-seqs 16 --max-num-batched-tokens 2048 --async-scheduling --enable-prefix-caching` |
| Engine env | `INKLING_SM120_NVFP4_KV=1 INKLING_SM120_INT8_LM_HEAD=1 INKLING_SM120_FP8_ATTN=1 INKLING_SM120_DFLASH2_INT8=1 TORCH_CUDA_ARCH_LIST=12.0` |
| Weights | pre-quantized bundle `jcbtc/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV` (~18.3 GB) |
| Drafter | `incoai/Inkling-2-Mini-DFlash2` (~0.5 GB) |
| Engine image | `vllm/vllm-openai:inkling-2-mini` @ `sha256:c2dc759f…1449e` (~9.97 GB amd64) |

The 1M configuration (`context-1m` preset) is intentionally **not** used in
this phase.

## Files

| File | Purpose |
|---|---|
| `config/ciru_env.sh` | Single source of truth: paths, pins, exact preset constants, the 20 overlay files |
| `ecohash_init.sh` | EcoHash console **Init Script** (~13 KB, under the 64 KB platform limit): storage guard → pinned package fetch → repo manifest → image sanity → model downloads (resume-safe, checksum-gated) → overlay bind → READY marker |
| `preflight_check.sh` | GPU/CC/driver/PyTorch-CUDA/vLLM/overlay/disk/network/integrity checks; hard failures vs warnings |
| `setup_environment.sh` | Mode detection (pod-image vs docker), verifies the Inkling2 base tree, installs HF CLI helpers |
| `download_models.sh` | Downloads bundle + drafter to the drive, SHA-256 verifies both, resume-safe, fails fast |
| `prepare_ciru.sh` | Stages the CIRU repo (checksummed), binds the 20-file overlay idempotently, import smoke test |
| `launch_512k.sh` | Launches the exact vision-512k preset on `0.0.0.0:18753`, API-key enforced, refuses without READY marker |
| `verify_server.sh` | Health, model ID, chat + reasoning, tool calling, vision, DFlash 2 runtime evidence (/metrics), NVFP4/FP8 log evidence, >100K prefill, opt-in near-512K stress |
| `benchmark_512k.sh` | Baseline: B=1 decode (T=0.0/0.6) + TTFT, 4K prefill, C=8 decode, ~120K prefill, peak VRAM, spec-decode counters, recorded environment → JSON + MD |
| `ssh_deploy.py` | Paramiko runner from the Z AI sandbox: upload / exec / deploy / fetch, host-key pinning via `--host-key` |
| `Dockerfile.ecohash-ssh` | Derived SSH image: pinned engine image + openssh-server + dispatch entrypoint (nothing else changed) |
| `docker/ecohash-entrypoint.sh` | Entrypoint wrapper: preserves upstream `vllm serve` semantics, lets platform boot commands run directly |
| `docker/build-ssh-image.yml` (activate: copy to `.github/workflows/build-ssh-image.yml`) | Reproducible GHCR build of the derived image (no local Docker needed) |
| `bundle/ciru-repo-main.tar.gz` | Checksummed copy of the CIRU repo for offline staging |
| `reference/ciru-repo/` | Browsable snapshot of the inspected CIRU repo (unchanged) |
| `sandbox-tools/` | Audit/verification tooling used in the Z AI sandbox (flag audit, package pinning, integrity, connectivity) |
| `DEPLOYMENT_NOTES.md` | Facts vs assumptions, image forensics, auth model, storage, deviations |
| `LAUNCH_FLAG_AUDIT.md` | Generated flag-by-flag comparison vs the CIRU preset |
| `REPORT.md` | Full phase history and audit outcome |

## The two access paths (both end in the identical launch command)

### Path A — no SSH needed (fallback)
Console-only, per docs.ecohash.com/gpu-compute/launching-instance:

1. **Cloud Drive** (fixed tiers 50/100/200/300/400/500 GB — 50 GB ≈ $5/mo is
   the practical minimum for ~19 GB of checkpoints + caches): create and
   remember its **mount path**, `/workspace`.
2. GPU instance: 1× `NVIDIA-RTX-PRO-6000-Blackwell-Server-Edition`
   ($1.89/GPU-hr on-demand), container image per **Final launch settings**
   below, mount the drive at `/workspace`.
3. **Init Script** field: paste `ecohash_init.sh`.
4. **Startup command**: `bash /workspace/ciru/ciru-deploy/launch_512k.sh`
   (populated by the init script from the pinned GitHub archive — no manual
   upload needed if the repo is public).
5. **Expose a public service URL**: tick, **service port `18753`**.
   Requests go through EcoHash's authenticated proxy (see DEPLOYMENT_NOTES §6).
6. Boot. The init script downloads + verifies everything; the startup command
   serves. Watch the pod log for `[ciru-init ...]` lines.

The **browser terminal** (console → instance → Terminal) is the documented
fallback for any image without OpenSSH; it works but cannot be automated from
outside the console (docs.ecohash.com/gpu-compute/accessing-terminal).

### Path B — SSH provided (fully autonomous)
SSH only works with an image that contains OpenSSH; the pinned engine image
does **not** (registry forensics in DEPLOYMENT_NOTES §5a). Use the derived
image `ghcr.io/aminstrator/inkling2-ecohash-ssh:c2dc759f-ssh` — built
automatically by GitHub Actions from the pinned digest, nothing re-built
except adding `openssh-server`. Launch with `ssh_enabled: true` and the
public key below; then:

```
python3 ssh_deploy.py --target "root@<host>:<port>" \
  --host-key "<ssh_host_fingerprint from the instance object>" deploy
```

which uploads the package, runs preflight → setup → download → prepare with
streamed logs, and stops before launch for a final confirmation.

### SSH public key (add to EcoHash; the private key never leaves the sandbox)

```
ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILwn29sk/3fVSmFQ/PQI5gcIhjIYdk8YbOatxs2IJ9Py ciru-inkling2-ecohash-deploy
```

## Final launch settings (RTX PRO 6000 · 1 GPU)

| Setting | Value |
|---|---|
| GPU type / count | `NVIDIA-RTX-PRO-6000-Blackwell-Server-Edition` / 1 (96 GB) |
| Container image | `ghcr.io/aminstrator/inkling2-ecohash-ssh:c2dc759f-ssh` (SSH) — or pinned upstream `vllm/vllm-openai:inkling-2-mini` + browser-terminal path |
| Digest of the base image | `sha256:c2dc759f5984f69c1e2418c6af7c26eb756f5ed2a8934c768ae1253645d1449e` |
| SSH | `ssh_enabled` + the public key above (only with the derived image) |
| Cloud Drive | **50 GB** (minimum selectable tier; ≈ $5/mo), mount path `/workspace` |
| Init Script | contents of `ecohash_init.sh` |
| Startup command | `bash /workspace/ciru/ciru-deploy/launch_512k.sh` |
| Public service URL | enabled, **service port `18753`** (`https://api.ecohash.com/gpu-instances/{id}/service/`, eco_-authenticated) |
| Duration | No end time (billed hourly; or a fixed 1–72 h run) |

## Client usage after launch

```bash
KEY=$(cat /workspace/ciru/config/api_key)   # generated on the instance by launch_512k.sh
curl -s https://api.ecohash.com/gpu-instances/<INSTANCE_ID>/service/v1/chat/completions \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $KEY" \
  -d '{"model":"main","messages":[{"role":"user","content":"Hello"}],
       "temperature":0.6,"top_p":1.0,
       "chat_template_kwargs":{"reasoning_effort":"low"}}'
```

Health: `GET …/service/health` · Models: `GET …/service/v1/models` (served id
`main`). The exact Authorization handling through the EcoHash proxy (vLLM key
vs `eco_` key vs both) is settled by the first-boot test in DEPLOYMENT_NOTES
§6b — if `401`s occur, that test resolves which layer is talking.

## Cost minimization (Phase 5 answer, short form)

Downloads happen **inside the EcoHash datacenter** from HF/Docker Hub (public
repos, no tokens); this sandbox cannot stage models (HF 429 from its IP; 8 GB
disk). A **50 GB Cloud Drive** (the smallest selectable tier, ≈ $5/month at
the docs' ≈ $0.10/GB·mo) keeps the ~19 GB of checkpoints + JIT caches across
restarts, so a second boot pays zero download time. No S3/GCS intermediary,
no shared filesystem, no paid extra beyond the drive itself. Full analysis:
DEPLOYMENT_NOTES.md §7.
