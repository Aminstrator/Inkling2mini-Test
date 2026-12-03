# CIRU Inkling-2-Mini · EcoHash RTX PRO 6000 — 512K Deployment Package

Autonomous deployment package for **CIRU Blackwell Edition v3** of
**Inkling-2-Mini** (512K context · Vision `image:4` · DFlash 2 K=7 · NVFP4
stack · native tool calling) on an **EcoHash RTX PRO 6000 96 GB** instance,
API on **`0.0.0.0:18753`**.

Everything here is derived from the real CIRU repository
(`github.com/ciru-ai/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV`, commit `dff576e`,
all 30 files SHA-256-verified against its `MANIFEST.sha256`) and from live
checks of EcoHash documentation, Docker Hub, and Hugging Face performed on
**2026-12-03**. Facts vs. assumptions are separated in
[DEPLOYMENT_NOTES.md](DEPLOYMENT_NOTES.md).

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

The 1M configuration (`context-1m` preset) is intentionally **not** used.

## Files

| File | Purpose |
|---|---|
| `config/ciru_env.sh` | Single source of truth: paths, pins, the exact preset constants, the 20 overlay files |
| `preflight_check.sh` | GPU/CC/driver/disk/network/image sanity before any big spend |
| `setup_environment.sh` | Detects mode (pod-image vs docker), verifies the Inkling2 base tree, installs HF CLI helpers |
| `download_models.sh` | Downloads bundle + drafter to the cloud drive, SHA-256 verifies both manifests |
| `prepare_ciru.sh` | Stages the CIRU repo (checksummed), binds the 20-file overlay, import smoke test |
| `launch_512k.sh` | Launches the exact vision-512k preset on `0.0.0.0:18753`, API-key enforced |
| `verify_server.sh` | Health, served model, chat, tool calling, vision, log evidence, >100K-token prefill |
| `benchmark_512k.sh` | Baseline: B=1 decode (T=0.0/0.6), 4K prefill, C=8 decode, ~120K prefill → JSON + MD |
| `ssh_deploy.py` | Paramiko runner from this sandbox: upload / exec / full deploy once you give the SSH command |
| `init_script_64k.sh` | EcoHash console **Init Script** (idempotent bootstrap, ~5 KB, under the 64 KB cap) |
| `bundle/ciru-repo-main.tar.gz` | Checksummed copy of the CIRU repo for offline staging |
| `DEPLOYMENT_NOTES.md` | Facts vs assumptions, RTX PRO 6000 analysis, deviations, EcoHash integration |

## Two deployment paths (both end in the identical launch command)

### Path A — no SSH needed (recommended; cheapest)
Uses EcoHash's documented GPU-instance model (custom image + init script +
startup command; browser terminal for inspection).

1. In the EcoHash console create a **Cloud Drive** (≥ 30 GB; docs example rate
   ≈ $0.10/GB-month → about $3/month per 30 GB) and mount it at `/workspace`.
2. Create the GPU instance with **container image**
   `vllm/vllm-openai:inkling-2-mini`
   (digest `sha256:c2dc759f5984f69c1e2418c6af7c26eb756f5ed2a8934c768ae1253645d1449e`).
3. **Init Script** field: paste `init_script_64k.sh`.
4. **Startup command**: `bash /workspace/ciru/ciru-deploy/launch_512k.sh`
   (after the package is uploaded once — step 5).
5. One-time package upload (any one):
   - Console/Jupyter upload of `ciru-deploy-package.tar.gz` (see below) to the
     drive, or
   - paste the few small scripts via the browser terminal, or
   - hand me the SSH command → I push it myself (Path B).
6. Boot. The init script downloads and verifies models (skips on later
   boots), binds the overlay, and the startup command serves on port 18753.

### Path B — SSH provided (fully autonomous)
You send me the EcoHash SSH command; I run:

```
python3 ssh_deploy.py --target "user@host:port" deploy
```

which uploads the package, then runs preflight → setup → download → prepare
with streamed logs, and stops before launch for a final confirmation.

## Client usage after launch

```bash
KEY=$(cat /workspace/ciru/config/api_key)
curl -s http://<ecohash-host>:18753/v1/chat/completions \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $KEY" \
  -d '{"model":"main","messages":[{"role":"user","content":"Hello"}],
       "temperature":0.6,"top_p":1.0,
       "chat_template_kwargs":{"reasoning_effort":"low"}}'
```

Health: `GET /health` · Models: `GET /v1/models` (served id `main`).
Verification and benchmark: `bash verify_server.sh`, `bash benchmark_512k.sh`.

## Cost minimization (Phase 5 answer, short form)

Downloads happen **inside the EcoHash datacenter** from HF/Docker Hub (their
docs: "bandwidth in our DCs is generous"); this sandbox cannot stage models
anyway (HF blocked from this IP; 8 GB disk). A ~30 GB cloud drive keeps the
~19 GB of checkpoints across restarts so a second boot pays zero download
time and zero re-pull of the engine image path. No S3/GCS intermediary, no
shared filesystem, no paid extra needed beyond the drive itself. Full
analysis: DEPLOYMENT_NOTES.md §5.
