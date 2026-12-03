# CIRU Inkling-2-Mini → EcoHash RTX PRO 6000 96 GB — Deployment Report

**Date:** 2026-12-03 · **Prepared in:** autonomous deployment-engineer sandbox (Debian 13, no GPU, no Docker, no root) · **Status: preparation complete — awaiting EcoHash instance launch and SSH access.**

Every item marked CONFIRMED below was verified by direct execution or live registry/API checks in the sandbox on 2026-12-03. Every item marked ASSUMPTION is validated automatically by `preflight_check.sh` at instance boot. The full fact/assumption split lives in [`DEPLOYMENT_NOTES.md`](DEPLOYMENT_NOTES.md).

---

## 1. Sandbox capabilities (Phase 1 — CONFIRMED)

| Item | Result |
|---|---|
| OS / arch | Debian 13 (trixie), x86_64, kernel 5.10 |
| CPU / RAM / disk | 2 vCPU Xeon, 4.1 GiB RAM, 8.0 GiB free disk |
| GPU | None — all GPU work happens on EcoHash |
| Docker | Not installed; no sudo → docker-mode only if the EcoHash pod itself provides docker |
| Internet | GitHub / codeload / PyPI / Docker Hub registry: OK · Hugging Face: HTTP 429 to this sandbox IP (persistent; irrelevant to deployment — downloads happen on EcoHash) |
| SSH | OpenSSH client absent and non-installable (no root) → **paramiko 5.1.0** covers SSH exec + SFTP (scp equivalent); raw `rsync` unavailable (shells out to the missing ssh binary) |

## 2. SSH capability and keypair (Phase 2 — CONFIRMED, re-tested live)

- Outbound TCP 22 verified by full SSH-2.0 banner handshake (re-run 2026-12-03 06:43 UTC: `SSH-2.0-eb0202c0` from github.com:22).
- Dedicated Ed25519 keypair generated **inside the sandbox**; private key chmod 600, never leaves the sandbox, never displayed:

```
ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILwn29sk/3fVSmFQ/PQI5gcIhjIYdk8YbOatxs2IJ9Py ciru-inkling2-ecohash-deploy
```

- Persistence **proven by demonstration**: the repo clone, keypair, and full deployment package survived a complete sandbox session restart. Files under `/home/z/my-project/` persist; running processes do not.
- `ssh_deploy.py` (paramiko) is ready: `upload` / `exec` / `deploy` / `fetch` subcommands with streamed logs.

## 3. Repository inspection (Phase 3 — CONFIRMED)

- Cloned `github.com/ciru-ai/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV`, branch `main`, commit `dff576e` **"Upgrade to CIRU Blackwell Edition v3 (E4M3 NVFP4, INT8/FP8 kernels, DFlash 2, Vision 512K/1M)"**. All 30 tracked files pass `sha256sum -c MANIFEST.sha256`.
- Deployment process extracted from `README.md`, `INSTALL.md`, `Dockerfile`, `serve.sh`, `scripts/serve.sh` (215 lines), `quantize_coda_nvfp4.py` (270 lines), the 20-file `overlay/vllm/` tree, and `benchmark/` receipts. A browsable snapshot of this repo is included at [`reference/ciru-repo/`](reference/ciru-repo/) and as a checksummed tarball in [`bundle/`](bundle/).
- **The documented 512K configuration** (`vision-512k` preset, copied verbatim into this package):

| Preset `vision-512k` | Value |
|---|---|
| Context | `--max-model-len 524288` (532,982 KV tokens with prefix caching) |
| Vision | `--limit-mm-per-prompt '{"image":4}'` |
| DFlash 2 | `--speculative-config {"method":"dflash","num_speculative_tokens":7,"draft_sample_method":"probabilistic","attention_backend":"FLASH_ATTN","kv_cache_dtype":"bfloat16"}` |
| Tools | `--reasoning-parser inkling --enable-auto-tool-choice --tool-call-parser inkling` (native tool calling) |
| KV | `--kv-cache-memory-bytes 8100000000 --kv-cache-dtype fp8` |
| Scheduling | `--max-num-seqs 16`, `--max-num-batched-tokens 2048`, `--async-scheduling`, `--enable-prefix-caching` |
| Engine env | `INKLING_SM120_NVFP4_KV=1`, `INKLING_SM120_INT8_LM_HEAD=1`, `INKLING_SM120_FP8_ATTN=1`, `INKLING_SM120_DFLASH2_INT8=1`, `TORCH_CUDA_ARCH_LIST=12.0` |
| CUDA graphs | `{"cudagraph_capture_sizes":[1,2,4,8,16,32,64,128]}` |

- **Artifacts verified against registries (2026-12-03):**

| Artifact | Check | Result |
|---|---|---|
| `vllm/vllm-openai:inkling-2-mini` (Docker Hub) | Hub tags API + registry | tag active; amd64 9,971,276,491 B ≈ 9.97 GB; pushed 2026-11-20; tag digest `sha256:c2dc759f…1449e` **matches the Dockerfile pin exactly** |
| Image internals | registry config blob | CUDA 13.0.3, Python 3.14, NCCL 2.31.2, entrypoint `["vllm","serve"]` |
| `jcbtc/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV` (HF) | repo tree | exists; `model-00001-of-00001.safetensors` 17.6 GB, `mtp.safetensors` 636 MB, `tokenizer.json` 26.2 MB, `hf_quant_config.json`, `WEIGHTS.sha256`, `MANIFEST.sha256`, `overlay/`, `scripts/`, `serve.sh` — the HF repo mirrors this GitHub repo + weights (~18.3 GB total) |
| `incoai/Inkling-2-Mini-DFlash2` (HF) | HF API (blobs=true) | exists; `model.safetensors` 494,983,424 B (~472 MB), BF16, `DFlash2DraftModel` (qwen3-based); ~0.99 GB repo total |
| `thinkingmachines/Inkling-2-Mini` rev `6e7c8248` | referenced by bundle | only needed for the optional self-quantize route |

- **Quantizer deliberately skipped**: we deploy the pre-quantized bundle; CIRU's INSTALL.md explicitly says to skip quantization when using pre-quantized weights. Saves ~60 s of GPU time and matches the documented path.
- **The original CIRU repository was never modified.** All deployment work lives in this package; overlays are copied into the engine package with timestamped backups (`prepare_ciru.sh`) or bind-mounted read-only by CIRU's own `scripts/serve.sh` in docker-mode.

## 4. Assets staged in the sandbox (Phase 4 — CONFIRMED)

| Asset | Size | Location |
|---|---|---|
| Deployment package (14 files) | 3.0 MB | this repository |
| Package tarball | 2.98 MB · SHA-256 `e7e577fea81d89a801cdda880586390f75cfab246335fbbb26aae48f6245965d` | `ciru-deploy-package-20261203.tar.gz` (sandbox) |
| CIRU repo snapshot (offline staging copy) | 2.82 MB | `bundle/ciru-repo-main.tar.gz` |
| CIRU repo clone (reference, no `.git`) | ~4.7 MB | `reference/ciru-repo/` |

**Deliberately not staged**: model weights (~18.3 GB + ~0.5 GB) and the engine image (~9.97 GB) — the sandbox has 8 GB free disk, no Docker, and HF is rate-limited from its IP. They download on EcoHash at datacenter bandwidth (Phase 5).

## 5. Transfer strategy — cost minimization (Phase 5)

1. **Primary**: download models + pull image **on the EcoHash instance** (datacenter bandwidth; HF + Docker Hub are public; no tokens needed). Cost = instance runtime seconds only, which is billed regardless.
2. **Persistence**: ~30 GB Cloud Drive at `/workspace` (docs example rate ≈ $0.10/GB-month ≈ $3/month per 30 GB) holds models, repo, caches, results → reboots re-pull only the engine image (~1–3 min) and pay zero model download time.
3. **Package delivery**: push to this GitHub repo (done), console/Jupyter upload of the tarball, browser-terminal paste, or SFTP once SSH exists.
4. **Fallbacks**: if HF were unreachable from the instance (not expected — EcoHash docs recommend `huggingface-cli download` there), stage via any S3/GCS bucket or EcoHash support bulk-transfer.
5. **Not used**: paid shared filesystem (single-instance workload), reserved nodes, sandbox-side staging. No purchases made; no instances launched by the sandbox.

## 6. Deployment package (Phase 6 — all scripts syntax-checked, overlay 20/20 matched)

| File | Purpose |
|---|---|
| `config/ciru_env.sh` | Single source of truth: paths, pins, exact preset constants, the 20 overlay files |
| `preflight_check.sh` | GPU / CC==12.0 / driver≥570 / disk / network / image sanity before any spend |
| `setup_environment.sh` | Mode detection (pod-image vs docker); verifies the Inkling2 base tree (8 anchor files); never installs a different vLLM |
| `download_models.sh` | Downloads bundle + drafter to the cloud drive; SHA-256 verifies both manifests; resume-safe |
| `prepare_ciru.sh` | Stages the CIRU repo (checksummed); binds the 20-file overlay with timestamped backups; import smoke test |
| `launch_512k.sh` | Launches the exact `vision-512k` preset on **`0.0.0.0:18753`**, **API-key enforced** |
| `verify_server.sh` | Health, served model (`main`), chat, native tool calling, vision, NVFP4/DFlash2/512K log evidence, >100K-token prefill |
| `benchmark_512k.sh` | Baseline: B=1 decode (T=0.0/0.6), 4K prefill, C=8 concurrent decode, ~120K prefill → JSON + Markdown, with CIRU's RTX 5090 reference numbers embedded |
| `init_script_64k.sh` | EcoHash console **Init Script** (~5 KB, under the 64 KB cap); idempotent, runs before the startup command at every pod start |
| `ssh_deploy.py` | Paramiko runner: `upload` / `exec` / `deploy` / `fetch` |
| `bundle/ciru-repo-main.tar.gz` | Checksummed CIRU repo for offline staging |
| `DEPLOYMENT_NOTES.md` | Facts vs assumptions, RTX PRO 6000 analysis, deviations, EcoHash integration details |
| `sandbox-tools/` | The verification scripts used in the sandbox (package integrity, connectivity re-tests, tarball rebuild) |

**Deviations from stock CIRU `serve.sh` (all deliberate, documented in DEPLOYMENT_NOTES §6):**
1. Public bind `0.0.0.0:18753` (stock binds loopback inside docker and maps host 18753→8000; without docker the flags apply directly to vLLM).
2. `--api-key` required (native vLLM flag) so the public endpoint is never unauthenticated. Key auto-generated once at `/workspace/ciru/config/api_key` (chmod 600), or supplied via `CIRU_API_KEY`. Clients: `Authorization: Bearer <key>`.
3. Pod-image launch path: overlay copied into the running vLLM package with backups; `launch_512k.sh` verifies all 20 files are byte-identical before serving.
4. `--kv-cache-memory-bytes 8100000000` kept as documented to reproduce the receipt exactly; optional 96 GB knobs documented but OFF by default.
5. 1M preset (`context-1m`) excluded per project instructions.

## 7. The 8-item status report

1. **SSH public key** — shown in §2; add it to EcoHash.
2. **SSH/SCP capability** — CONFIRMED live (paramiko; port-22 banner handshake OK; SFTP covers scp/rsync needs). Caveat: one stale EcoHash docs page says "no SSH" — treat SSH as likely-but-unverified until the instance exists; Path A needs no SSH at all.
3. **Persistence** — CONFIRMED both sides: sandbox files survive restarts (proven); EcoHash container FS is ephemeral → everything valuable goes on the Cloud Drive.
4. **Deployment directory** — this GitHub repository + sandbox copy at `/home/z/my-project/download/ciru-inkling2-ecohash/`; original CIRU clone untouched.
5. **Downloaded files + sizes** — §4.
6. **Remaining downloads** (all on EcoHash): ~18.3 GB bundle, ~0.5 GB DFlash 2, ~9.97 GB engine image (pulled by digest). Minimum 21 GB free; recommend ≥30 GB Cloud Drive.
7. **Exact post-launch commands** — §8 below.
8. **Unresolved compatibility issues** — §9 below.

## 8. Exact post-launch commands

**Path B — SSH provided (fully autonomous):**
```
python3 ssh_deploy.py --target "user@host:port" deploy        # upload + preflight → setup → download → prepare
python3 ssh_deploy.py --target "user@host:port" exec "cd /workspace/ciru/ciru-deploy && nohup bash launch_512k.sh > launch.out 2>&1 &"
python3 ssh_deploy.py --target "user@host:port" exec "cd /workspace/ciru/ciru-deploy && bash verify_server.sh && bash benchmark_512k.sh"
```

**Path A — no SSH needed (console only):**
1. Mount a ≥30 GB Cloud Drive at `/workspace`.
2. Create the GPU instance with container image `vllm/vllm-openai:inkling-2-mini` (digest `sha256:c2dc759f5984f69c1e2418c6af7c26eb756f5ed2a8934c768ae1253645d1449e`).
3. Paste `init_script_64k.sh` into the Init Script field.
4. Upload this package once (tarball via console/Jupyter, or paste scripts via browser terminal).
5. Startup command: `bash /workspace/ciru/ciru-deploy/launch_512k.sh`.
6. Boot: init script downloads/verifies models and binds the overlay; startup command serves on port 18753.

**Client usage after launch:**
```
KEY=$(cat /workspace/ciru/config/api_key)
curl -s http://<ecohash-host>:18753/v1/chat/completions \
  -H "Content-Type: application/json" -H "Authorization: Bearer $KEY" \
  -d '{"model":"main","messages":[{"role":"user","content":"Hello"}],
       "temperature":0.6,"top_p":1.0,"chat_template_kwargs":{"reasoning_effort":"low"}}'
```
Health: `GET /health` · Models: `GET /v1/models` (served id `main`).

## 9. Compatibility analysis — RTX PRO 6000 (96 GB, Blackwell, SM120)

**CONFIRMED:**
- CIRU's overlay and env (`TORCH_CUDA_ARCH_LIST=12.0`, `*_sm120` kernels) target compute capability 12.0 = the GB202 family. RTX 5090 is CC 12.0; RTX PRO 6000 Blackwell is the same GB202 die family at CC 12.0 (NVIDIA CUDA GPU list).
- More VRAM (96 vs 32 GB) is strictly beneficial: no preset constant assumes 32 GB bounds (`--kv-cache-memory-bytes` is a cap, `--gpu-memory-utilization 0.84` a fraction).

**ASSUMPTIONS (validated automatically at preflight / verify):**
1. EcoHash host driver supports the CUDA-13.0.3 userland (r580-class; or vLLM CUDA-compat path). Evidence: EcoHash rents RTX PRO 6000 SKUs publicly. Preflight hard-checks driver ≥ 570 and CC == 12.0.
2. Triton/FlashInfer JIT compiles cleanly for sm_120 on RTX PRO 6000 — same JIT path CIRU validates on RTX 5090 (2–3 min first boot).
3. The overlay's `*_sm120` kernels are arch-specific, not SKU-specific (same CC 12.0) — expected to run unchanged.
4. ECC GDDR7 (PRO) vs non-ECC (GeForce): no functional impact on these kernels.
5. **Not confirmed by CIRU anywhere**: README/INSTALL name only RTX 5090; nothing documents RTX PRO 6000. This is why preflight hard-checks CC/driver and `verify_server.sh` greps all four `INKLING_SM120_*` init lines before declaring success.
6. EcoHash-specific unknowns: whether a raw GPU instance accepts an arbitrary Docker Hub image, and how port 18753 is exposed publicly (User-Inference instances have a documented platform proxy; raw instances use the console mechanism). Both resolve in minutes on the live console; fallbacks documented in DEPLOYMENT_NOTES §5/§7.

## 10. Guardrails in force

The sandbox will not: launch/terminate instances, purchase storage, spend credits, change the model or drafter, remove Vision or DFlash 2, switch inference engines, or start the 1M experiment — without explicit approval. The 512K Vision + DFlash 2 configuration is fixed as documented above.
