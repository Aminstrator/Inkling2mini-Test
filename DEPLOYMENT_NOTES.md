# DEPLOYMENT NOTES — facts, assumptions, deviations

Prepared 2026-12-03 by the deployment-engineer sandbox. Every "CONFIRMED"
item below was verified by direct execution/inspection in this session, not
assumed. Every "ASSUMPTION" item must be validated on the EcoHash instance
(preflight does this automatically).

## 1. CIRU repository — CONFIRMED

- Cloned `github.com/ciru-ai/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV`
  (branch `main`, commit `dff576e` "Upgrade to CIRU Blackwell Edition v3 …").
- All 30 tracked files pass `sha256sum -c MANIFEST.sha256` in the sandbox.
- Deployment process extracted from `README.md`, `INSTALL.md`, `Dockerfile`,
  `serve.sh`, `scripts/serve.sh` (215 lines), `scripts/quantize_coda_nvfp4.py`
  (270 lines), the 20-file `overlay/vllm/` tree, and `benchmark/` receipts.
- The quantizer is **not needed**: we deploy the pre-quantized bundle; the
  quantizer exists for self-quantizing from
  `thinkingmachines/Inkling-2-Mini` (rev `6e7c8248`) and is GPU-bound
  (~60 s on RTX 5090) — skipped to save GPU time, matching CIRU's own
  INSTALL.md guidance ("Skip this step if you downloaded pre-quantized …").
- The original repository is **never modified**: overlays are copied into the
  engine package with timestamped backups (`prepare_ciru.sh`), or bind-mounted
  read-only by CIRU's own `scripts/serve.sh` in docker-mode.

## 2. Artifacts — CONFIRMED against registries (2026-12-03)

| Artifact | Check | Result |
|---|---|---|
| `vllm/vllm-openai:inkling-2-mini` (Docker Hub) | Hub tags API + registry | tag active; amd64 9,971,276,491 B ≈ 9.97 GB; pushed 2026-11-20 by `vllmbot`; **tag digest `sha256:c2dc759f…1449e` matches the Dockerfile pin exactly** |
| Image internals | registry config blob | CUDA 13.0.3, Python 3.14 (`/usr/local/lib/python3.14/dist-packages`), NCCL 2.31.2, entrypoint `["vllm","serve"]`, built from a vLLM source checkout (commit label scrubbed as "local/dev") |
| `jcbtc/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV` (HF) | repo tree (via out-of-band fetch; API rate-limits this sandbox IP) | exists; `model-00001-of-00001.safetensors` 17.6 GB, `mtp.safetensors` 636 MB, `tokenizer.json` 26.2 MB, `hf_quant_config.json` 67.5 kB, plus `WEIGHTS.sha256`, `MANIFEST.sha256`, `overlay/`, `scripts/`, `serve.sh`, `Dockerfile` — the HF repo mirrors this GitHub repo + weights |
| `incoai/Inkling-2-Mini-DFlash2` (HF) | HF API (blobs=true) | exists; sha `4f9088ea`; `model.safetensors` 494,983,424 B (~472 MB), BF16, `DFlash2DraftModel` (qwen3-based); total repo ~0.99 GB |
| `thinkingmachines/Inkling-2-Mini` rev 6e7c8248 | referenced by bundle | not needed for deployment (pre-quantized path); only for the optional self-quantize route |

**Not staged in the sandbox** (deliberately):
- The 18.3 GB bundle and 0.5 GB drafter: HF returns HTTP 429 to this sandbox
  IP (CloudFront rate-limit; persistent across endpoints/UA), and the sandbox
  has only 8 GB free disk anyway. Downloads happen on EcoHash.
- The 9.97 GB image: no docker in the sandbox; pulled on EcoHash by digest.

## 3. Sandbox capabilities — CONFIRMED (Phase 1)

| Item | Result |
|---|---|
| OS / arch | Debian 13 (trixie), x86_64, kernel 5.10 |
| CPU / RAM / disk | 2 vCPU Xeon, 4.1 GiB RAM, 8.0 GiB free disk |
| GPU | **none** (no `nvidia-smi`, no `/dev/nvidia*`) |
| Docker | **not installed**; no sudo/root → cannot install; docker-mode runs only if the EcoHash pod itself provides docker |
| Git / Python | git 2.47.3, Python 3.12.16 (venv) — both usable |
| Internet | GitHub, codeload (tarballs), PyPI, Docker Hub/registry: **OK**; Hugging Face: **HTTP 429 at CloudFront (blocked for this IP)** |
| SSH | OpenSSH client absent and non-installable (no root); **paramiko 5.1.0 works** (verified Ed25519 keygen + banner handshake to github.com:22); SFTP covers scp/rsync needs; raw `rsync` unavailable (it shells out to the missing ssh binary) |
| Outbound port 22 | open (full SSH-2.0 banner exchange completed) |
| Persistence | everything under `/home/z/my-project/` persists across sandbox restarts (demonstrated this session: the repo clone survived a session restart); running processes do not persist |
| Practical size limits | sandbox disk ≈ 8 GB total working set; no dedicated upload endpoint — transfers out go via SFTP from here, or via GitHub/PyPI registries |

## 4. SSH keypair (Phase 2) — DONE

- Ed25519 keypair generated **inside the sandbox** at
  `/home/z/my-project/.ssh/ciru_ecohash_ed25519` (chmod 600; `.pub` 644).
- Private key never leaves the sandbox; only the public key was displayed.
- Key survives sandbox restarts (persists under `/home/z/my-project/`).
- `ssh_deploy.py` (paramiko) is ready to run `upload` / `exec` / `deploy` /
  `fetch` the moment the EcoHash SSH command exists.
- Note: EcoHash docs indicate the SSH tunnel key is re-minted on instance
  rebuilds — if you rebuild the instance, expect to update the authorized key
  or the connection command.

## 5. EcoHash integration — what the docs say (checked 2026-12-03)

CONFIRMED from docs.ecohash.com:
- GPU instances are **containerized Linux environments**, 1–8 GPUs, with
  **SSH and web-terminal access** (docs landing page) and a boot sequence
  `sshSetup → sshd → ssh tunnel → INIT SCRIPT → startup command` (init
  scripts page). One older page ("Uploading files") still says "we don't
  offer SSH … pipe via Jupyter upload or cloud-intermediary" — a **stale
  contradiction**; treat SSH availability as likely but unverified until the
  instance exists. Package supports both worlds.
- **Init scripts**: bash, ≤ 64 KB, run to completion before the startup
  command at *every* pod start; non-zero exit skips the startup command but
  keeps SSH alive; not available on Jupyter images.
- **Storage**: Cloud Drive = Ceph RBD, one instance at a time, auto-detach on
  terminate, up to 8 per instance, ~$0.10/GB-month (docs example: 100 GB =
  $10/month), prorated daily; Shared Filesystem = CephFS, multi-instance.
- **Container FS is ephemeral**: "Files in the container's default filesystem
  are lost when the instance terminates." → everything valuable goes on the
  cloud drive; the docker-image pull and JIT caches are re-created per boot
  (pulls are datacenter-speed; Triton/FlashInfer caches persist on the drive).
- **Auth on the platform**: platform + user-inference API calls use
  `Authorization: Bearer eco_…` against `https://api.ecohash.com/v1`
  (model id `name:instance_id`; custom containers get a verbatim pass-through
  proxy at `/inference-instances/<id>/proxy/<path>`).
- **Third-party image caveat**: docs warn many third-party images "don't
  include OpenSSH, so SSH won't connect — use the browser terminal or a
  platform image". The pinned CIRU image is an official vLLM production
  image; SSH presence inside it is an ASSUMPTION to verify (fallback: browser
  terminal; the deployment needs no SSH at all).

Transfer strategy (cheapest/fastest/reliable):
1. **Primary**: download models + pull image **on the EcoHash instance**
   (datacenter bandwidth; HF + Docker Hub are public; no tokens needed).
   Cost = instance runtime seconds only, which it bills regardless.
2. **Persistence**: ~30 GB cloud drive at `/workspace` holds models, repo,
   caches, results → reboots re-pull only the engine image (~1–3 min).
3. **Package delivery**: one-time upload of `ciru-deploy-package.tar.gz`
   (~100 KB) via console/Jupyter, paste of scripts via browser terminal, or
   SFTP from here once SSH exists.
4. **Fallbacks**: if HF is unreachable from the instance (not expected —
   docs explicitly recommend `huggingface-cli download` there), stage via any
   S3/GCS bucket, or via EcoHash support bulk-transfer (docs mention it for
   TB-scale). This sandbox cannot be the source (HF 429 + 8 GB disk).
5. **Not used**: paid shared filesystem (single-instance workload), paid
   reserved nodes, sandbox-side staging.

## 6. Deviations from stock CIRU serve.sh (all deliberate, all documented)

1. **Public bind**: CIRU defaults to `127.0.0.1:18753`; the project requires
   `0.0.0.0:18753`. serve.sh already supports `--host 0.0.0.0`; in pod-image
   mode we pass `--host 0.0.0.0 --port 18753` to vLLM directly (the stock
   script instead maps host 18753 → container 8000; without docker there is
   no mapping, so the flags apply directly). All other flags identical.
2. **API key required** (`--api-key`, a native vLLM flag): because the API is
   now reachable on a public interface. Stock serve.sh has no auth because it
   binds loopback. Key auto-generated once and stored at
   `$CIRU_ROOT/config/api_key` (chmod 600), or supplied via `CIRU_API_KEY`.
   Client header: `Authorization: Bearer <key>`. If EcoHash is later used via
   a User Inference instance, the platform's `eco_…` bearer fronts the proxy
   as well (defense in depth).
3. **Pod-image launch path**: the pod *is* the pinned image, so the 20 overlay
   files are copied into the running vLLM package (Dockerfile-equivalent,
   with backups) instead of docker bind-mounts. Import smoke test guards
   against engine mismatch. `launch_512k.sh` verifies all 20 files are
   byte-identical before serving.
4. **`--kv-cache-memory-bytes 8100000000` kept as documented** to reproduce
   the 512K receipt exactly on first boot (the 96 GB card runs it with large
   headroom). Optional 96 GB knobs are documented but OFF by default:
   `--kv-bytes` raise for a bigger KV pool, `--gpu-memory-utilization` raise —
   only with your approval, since they change the documented configuration.
5. **1M preset excluded**: per project instructions.

## 7. RTX PRO 6000 compatibility — analysis

CONFIRMED:
- RTX PRO 6000 Blackwell is a 96 GB GDDR7 (ECC) Blackwell GPU (NVIDIA product
  pages). The CIRU overlay and env (`TORCH_CUDA_ARCH_LIST=12.0`,
  `*_sm120` kernels, `sm_120` in the title) target **compute capability 12.0**,
  which is the GB202 family (RTX 5090 is CC 12.0; RTX PRO 6000 Blackwell is
  the same GB202 die family and is listed at CC 12.0 in NVIDIA's CUDA GPU
  list).
- More VRAM (96 GB vs 32 GB) is strictly beneficial for the documented
  presets; nothing in the preset constants assumes 32 GB upper bounds —
  `--kv-cache-memory-bytes 8100000000` is a cap, `--gpu-memory-utilization
  0.84` is a fraction.
- The engine image ships `VLLM_ENABLE_CUDA_COMPATIBILITY=0` but the host
  driver on EcoHash is the compatibility boundary; INSTALL.md requires
  driver ≥ 570 and the image's CUDA is 13.0.3 (needs r580-class driver for
  CUDA 13, or vLLM's CUDA-compat layer). EcoHash hosts GB202 rental SKUs
  publicly, so a Blackwell-capable driver is expected. **Verify at preflight
  (it checks driver ≥ 570 and CC 12.0 automatically).**

ASSUMPTIONS (to validate on the instance, in order):
1. EcoHash host driver supports the CUDA-13.0.3 userland (r580+; or compat
   path works). *Evidence*: EcoHash rents RTX PRO 6000 SKUs publicly.
2. Triton/FlashInfer JIT compile cleanly for sm_120 on RTX PRO 6000 — the
   same JIT path CIRU validates on RTX 5090 (first boot 2–3 min compile).
3. The overlay's `*_sm120` Triton kernels are arch-specific but not
   SKU-specific (same CC 12.0): expected to run unchanged.
4. ECC GDDR7 (PRO) vs non-ECC (GeForce): no functional impact on these
   kernels; minor throughput differences possible.
5. **Not confirmed by CIRU anywhere**: the README/INSTALL name only RTX 5090.
   Nothing documents RTX PRO 6000. This is exactly why `preflight_check.sh`
   hard-checks CC == 12.0 and driver ≥ 570 and why `verify_server.sh` greps
   for all four `INKLING_SM120_*` init lines before declaring success.
6. EcoHash-specific unknowns: whether a GPU instance can use an arbitrary
   Docker Hub image as its container image (docs have a "Container images"
   section; exact support matrix not fetched before the tool budget ran out),
   and how a raw GPU instance's port 18753 is exposed publicly (User
   Inference instances have a documented proxy; raw GPU instances appear to
   need the console's port/URL mechanism). Both resolve in minutes on the
   live console — if custom images are unavailable, fallback is docker-mode
   inside a platform image, or EcoHash support.

## 8. Verification & benchmark design (Phase 8 preview)

`verify_server.sh`: /health; `/v1/models` id `main`; chat at documented
sampling (T=0.6, top_p=1.0, `reasoning_effort: low`); native tool-calling
round-trip; vision request (image_url) under the `{"image":4}` limit;
startup-log evidence for 512K max-model-len, DFlash 2, NVFP4 KV, INT8 lm_head,
FP8 attention; >100K-token prefill. `benchmark_512k.sh`: B=1 decode at both
documented temperatures, 4K prefill, C=8 concurrent decode, ~120K prefill →
JSON + Markdown receipt in `$CIRU_ROOT/results/`, with CIRU's RTX 5090
reference numbers embedded for comparison.
