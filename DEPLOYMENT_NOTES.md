# DEPLOYMENT NOTES — facts, assumptions, deviations (audit v2)

Prepared 2026-12-03 by the deployment-engineer sandbox; revised the same day
after the full technical audit. Every "CONFIRMED" item below was verified by
direct execution/inspection or fetched from the cited documentation during
this session, not assumed. Every "ASSUMPTION" item is validated automatically
by `preflight_check.sh` / `verify_server.sh` at boot, or is explicitly marked
as requiring a small live test. Original: see git history; this version
supersedes all earlier storage/auth/SSH statements.

## 1. CIRU repository — CONFIRMED

- Cloned `github.com/ciru-ai/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV`
  (branch `main`, commit `dff576e1fe1e609866fb21d6f1c1e2e276e3485f`,
  "Upgrade to CIRU Blackwell Edition v3 …"). All 30 tracked files pass
  `sha256sum -c MANIFEST.sha256` in the sandbox.
- Deployment process extracted from `README.md`, `INSTALL.md`, `Dockerfile`,
  `serve.sh`, `scripts/serve.sh` (215 lines), `scripts/quantize_coda_nvfp4.py`
  (270 lines), the 20-file `overlay/vllm/` tree, and `benchmark/` receipts.
- The quantizer is **not needed**: we deploy the pre-quantized bundle; the
  quantizer exists for self-quantizing from `thinkingmachines/Inkling-2-Mini`
  (rev `6e7c8248`) and is GPU-bound (~60 s on RTX 5090) — skipped per CIRU's
  own INSTALL.md ("Skip this step if you downloaded pre-quantized …").
- The original repository is **never modified**: overlays are copied into the
  engine package with backups (`prepare_ciru.sh`, idempotent), or
  bind-mounted read-only by CIRU's own `scripts/serve.sh` in docker-mode.
- Engine-command audit: `LAUNCH_FLAG_AUDIT.md` (generated) — every vLLM flag
  and engine env var identical to the documented `vision-512k` preset.

## 2. Artifacts — CONFIRMED against registries (2026-12-03)

| Artifact | Check | Result |
|---|---|---|
| `vllm/vllm-openai:inkling-2-mini` (Docker Hub) | Hub tags API + registry | tag active; amd64 manifest `sha256:a485440c…6f6bc`; list digest `sha256:c2dc759f…1449e` matches the Dockerfile pin exactly; 9,971,276,491 B compressed amd64; pushed 2026-11-20 |
| Image internals | registry config blob | CUDA 13.0.3, Python 3.14, NCCL 2.31.2, `ENTRYPOINT ["vllm","serve"]`, no CMD, WorkingDir `/vllm-workspace`, runs as root, `VLLM_ENABLE_CUDA_COMPATIBILITY=0`, 42 non-empty layers |
| `jcbtc/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV` (HF) | repo tree | exists; `model-00001-of-00001.safetensors` 17.6 GB, `mtp.safetensors` 636 MB, `tokenizer.json` 26.2 MB, `hf_quant_config.json`, plus `WEIGHTS.sha256`, `MANIFEST.sha256`, `overlay/`, `scripts/`, `serve.sh`, `Dockerfile` — the HF repo mirrors this GitHub repo + weights (~18.3 GB total) |
| `incoai/Inkling-2-Mini-DFlash2` (HF) | HF API (blobs=true) | exists; `model.safetensors` 494,983,424 B (~472 MB), BF16, `DFlash2DraftModel` (qwen3-based); total repo ~0.99 GB. Size gate + recorded sha256 in `download_models.sh`/`ecohash_init.sh` |
| `thinkingmachines/Inkling-2-Mini` rev 6e7c8248 | referenced by bundle | not needed for deployment (pre-quantized path); only for the optional self-quantize route |

**Not staged in the sandbox** (deliberately): the 18.3 GB bundle + 0.5 GB
drafter (HF returns HTTP 429 to this sandbox IP, and the sandbox has 8 GB
free disk), the 9.97 GB image (no docker here). All download/pull on EcoHash.

## 3. Sandbox capabilities — CONFIRMED (Phase 1)

| Item | Result |
|---|---|
| OS / arch | Debian 13 (trixie), x86_64, kernel 5.10 |
| CPU / RAM / disk | 2 vCPU Xeon, 4.1 GiB RAM, 8.0 GiB free disk |
| GPU | **none** (no `nvidia-smi`, no `/dev/nvidia*`) |
| Docker | **not installed**; no sudo/root → cannot install; docker-mode runs only if the EcoHash pod itself provides docker |
| Git / Python | git 2.47.3, Python 3.12.16 (venv) — both usable |
| Internet | GitHub, codeload, PyPI, Docker Hub/registry: **OK**; Hugging Face: **HTTP 429 at CloudFront (blocked for this IP)** |
| SSH | OpenSSH client absent and non-installable (no root); **paramiko 5.1.0 works** (Ed25519 keygen + banner handshake to github.com:22); SFTP covers scp/rsync needs; raw `rsync` unavailable |
| Outbound port 22 | open (full SSH-2.0 banner exchange completed, re-verified 2026-12-03) |
| Persistence | everything under `/home/z/my-project/` persists across sandbox restarts (demonstrated twice); running processes do not |
| Practical size limits | sandbox disk ≈ 8 GB working set; no dedicated upload endpoint |

## 4. SSH keypair (Phase 2) — DONE

- Ed25519 keypair generated **inside the sandbox** at
  `/home/z/my-project/.ssh/ciru_ecohash_ed25519` (chmod 600; `.pub` 644).
- Private key never leaves the sandbox; only the public key is displayed:
  `ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILwn29sk/3fVSmFQ/PQI5gcIhjIYdk8YbOatxs2IJ9Py ciru-inkling2-ecohash-deploy`
- `ssh_deploy.py` now pins the host key: pass the instance object's
  `ssh_host_fingerprint` via `--host-key` (EcoHash documents that field).
- EcoHash docs note: the SSH tunnel key is tied to the instance; expect to
  re-provision after a rebuild.

## 5. SSH on the pinned image — INVESTIGATED (audit §2)

### 5a. Image forensics (registry API, no Docker needed) — CONFIRMED
- Pulled the amd64 manifest (`sha256:a485440c…6f6bc`) and the config blob
  (`sha256:7cc4b52e…556d`) of `vllm/vllm-openai:inkling-2-mini` at the pinned
  digest by digest.
- **113 history entries, 42 non-empty layers, ZERO commands touching
  openssh/sshd/ssh**: the Debian-based base installs only gnupg2/curl/
  ca-certificates/CUDA/Python/vLLM tooling. `openssh-server` can only enter
  via a visible RUN or COPY — neither exists. **Conclusion: the image does
  not contain `sshd`; EcoHash SSH (`ssh_enabled: true`, boot sequence
  `sshSetup → sshd → ssh tunnel → …`) cannot become ready on it.** EcoHash's
  docs agree: "SSH needs OpenSSH in the image; platform images have it, most
  third-party images don't" and "if [ssh_command] never appears, the image
  has no OpenSSH".
- Entrypoint interference: `ENTRYPOINT ["vllm","serve"]` with no CMD. EcoHash
  "startup command … overrides the image's command" — if that override
  replaces only CMD (docker semantics), the boot command would be fed to
  `vllm serve` as arguments and break. Whether EcoHash overrides entrypoint
  too is **not documented → live-verify** (one console boot answers it).

### 5b. Chosen resolution: derived image (Option A), built by GitHub Actions
- `Dockerfile.ecohash-ssh`: `FROM vllm/vllm-openai@sha256:c2dc759f…1449e`
  (digest-pinned) + `apt-get install openssh-server tmux` + hardened
  sshd_config (key-only root) + `docker/ecohash-entrypoint.sh`. **Nothing
  CUDA/Python/vLLM is rebuilt or replaced** — one apt layer on top.
- The entrypoint wrapper preserves upstream behaviour (`vllm serve` for
  path/flag invocations — CIRU docker-mode still works) and executes platform
  boot commands (`bash …`, `sleep infinity`) directly.
- `docker/build-ssh-image.yml (activate: copy to .github/workflows/)` builds and pushes
  `ghcr.io/aminstrator/inkling2-ecohash-ssh:c2dc759f-ssh` automatically on
  push; reproducible (digest-pinned base), free, no local Docker needed.
  EcoHash supports GHCR pulls (public package: no credentials; private
  package: register a classic PAT with `read:packages` in the console).
- **Verified in the sandbox without GPU/Docker**: base digest existence +
  config provenance (registry API), Dockerfile + entrypoint logic
  (`bash -n`, case-dispatch review), workflow YAML syntax, docker-run smoke
  step included in the workflow itself. **Not verifiable here**: the apt
  layer inside the real image, sshd startup, EcoHash's sshSetup handshake —
  all covered by the workflow build log and the first-boot preflight.

### 5c. Option B (browser terminal) — documented, NOT autonomous
- EcoHash's browser-terminal docs are explicit: it works on **any** image
  (even without OpenSSH) but "**cannot be automated or accessed outside the
  console interface**"; 60-min idle timeout; single session.
- Therefore the Z AI sandbox **cannot** drive it autonomously (no API, no
  external WebSocket). It remains a human fallback for the user.

### 5d. Recommendation
Primary: **derived image + Path B (SSH)** for autonomous deployment;
fallback: pinned upstream image + Path A (console, browser terminal for
inspection). Both paths run the identical init/startup scripts.

## 6. Networking and authentication on a raw GPU instance (audit §3)

### 6a. What the docs establish (docs.ecohash.com/api-reference/gpu-instances)
- A raw GPU instance exposes **one** container port publicly through the
  platform proxy: launch with `service_port: 18753` (or the console
  "Expose a public service URL" checkbox) → the endpoint is
  **`https://api.ecohash.com/gpu-instances/{id}/service/`**
  (`/gpu-instances/{service_alias}/service/` for a stable alias).
- The service proxy is **"authenticated with the same key"** — i.e. the
  platform `Authorization: Bearer eco_…` key guards the URL.
- There is **no documented direct public host:port** to the container; the
  only other documented access paths are the eco_-authenticated proxy and
  the owner's SSH tunnel. No unauthenticated bypass path exists in the docs.
- The managed **User Inference** product (model instances behind
  `api.ecohash.com/v1` with model ids `name:instance_id`) is a **separate
  product**; its semantics do not apply to our raw GPU instance except for
  the shared `eco_` key concept.

### 6b. The open question, and how it is settled (LIVE TEST at first boot)
Whether the proxy **forwards the client's `Authorization` header verbatim**
to the container is NOT documented. Four cases, one 4-curl test resolves it:

| Case | Proxy behaviour | Resulting auth model | Action |
|---|---|---|---|
| 1 | requires `eco_…`, forwards verbatim | conflict (eco_ key ≠ vLLM key) | set `REQUIRE_API_KEY=0` — platform auth gates the proxy; documented, acceptable (no direct port exposure) |
| 2 | requires `eco_…`, strips/replaces the header | single auth: platform | keep `REQUIRE_API_KEY=1` impossible through proxy → same as case 1 for proxied clients; vLLM key still guards SSH-tunnel/localhost access |
| 3 | forwards verbatim, no eco_ requirement | single auth: vLLM | keep `REQUIRE_API_KEY=1` as-is |
| 4 | forwards verbatim AND accepts either key | dual independent layers | keep `REQUIRE_API_KEY=1`; clients send the vLLM key |

Test (first boot, from the instance or via SSH):
```
curl -s -o /dev/null -w '%{http_code}\n' https://api.ecohash.com/gpu-instances/<ID>/service/health                      # no auth
curl -s -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer eco_…" https://api.ecohash.com/gpu-instances/<ID>/service/health   # platform key
curl -s -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer <vllm-key>" https://api.ecohash.com/gpu-instances/<ID>/service/health   # vLLM key
curl -s -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer <vllm-key>" http://127.0.0.1:18753/health            # direct local
```
Until this test, `REQUIRE_API_KEY=1` stays **on** (safe default: worst case
proxied requests 401; the server can never be unauthenticated). The rule
holds regardless: **never remove vLLM auth without an established network
model; never expose an unauthenticated server.**

### 6c. Client usage meanwhile
- Through the proxy: `https://api.ecohash.com/gpu-instances/<ID>/service/v1/…`
  with the vLLM key (case 3/4) — documented in README.md.
- Through an SSH tunnel (owner-only): `ssh -L 18753:127.0.0.1:18753 …` then
  `http://127.0.0.1:18753/...` with the vLLM key — always works.

## 7. Storage — CONFIRMED tiers (audit §5)

- EcoHash Cloud Drives are **fixed tiers only**: `size_gb` ∈
  **{50, 100, 200, 300, 400, 500} GB** (docs.ecohash.com/api-reference/storage,
  `POST /cloud-drives`). A custom 30 GB volume **cannot** be created; the
  earlier "30 GB" recommendation was wrong and is removed everywhere.
- Billing: per GB per month, prorated daily at the per-GB rate
  (≈ $0.10/GB·mo ⇒ **50 GB ≈ $5/mo**, 100 GB ≈ $10/mo). Up to 8 drives per
  account; auto-detach on instance termination; mount path chosen at attach.
- **Recommended: 50 GB at `/workspace`.** Need: bundle 18.3 GB + drafter
  0.5 GB + repo ~8 MB + JIT caches (Triton/FlashInfer, GB-scale) + logs +
  results + working headroom ⇒ ~21 GB hard minimum; 50 GB gives ~29 GB of
  headroom. 100 GB is unnecessary this phase; if the 1M experiment is later
  approved, re-evaluate then.
- Instance scratch: 1-GPU instances include ~400 GiB local scratch (ephemeral)
  — good for temp files, never for checkpoints. Whole-node instances expose
  an ephemeral scratch at `/workspace`; a Cloud Drive mounted there overrides
  it — the init script verifies the mount before writing anything large.

## 8. Init / startup lifecycle (audit §4) — the new contract

Boot order (docs): `sshSetup → sshd → ssh tunnel → INIT SCRIPT → startup
command`; init ≤ 64 KB; non-zero exit ⇒ startup command skipped, pod stays up
with SSH; changes under `/etc` or `/usr/local` do not persist across boots.

`ecohash_init.sh` (replaces `init_script_64k.sh`; the name never referred to
64K context) implements, in order:
1. `/workspace` mount + free-space guard (≥ 25 GB) **before any large write**.
2. Deployment package from the **pinned GitHub commit archive** (SHA-256
   verified) with a manually-uploaded tarball as the documented fallback —
   no forgotten uploads. Constants are pinned by `sandbox-tools/pin_package.py`.
3. **Required-scripts check before any model download** (fixes the old
   "downloads 19 GB, then discovers launch script missing" ordering bug).
4. CIRU repo staging + `MANIFEST.sha256` verification (bundled tarball or
   pinned upstream commit `dff576e1fe1e609866fb21d6f1c1e2e276e3485f`).
5. Pod-image sanity (vLLM importable + 8 Inkling2 anchor files) — wrong image
   aborts before downloads.
6. HF connectivity probe (3 tries) → bundle download (hf resume-safe) →
   `WEIGHTS.sha256` + `MANIFEST.sha256` verification → **die on any failure**;
   drafter download → byte-size gate (494,983,424 B) + recorded sha256.
7. `setup_environment.sh` + `prepare_ciru.sh` (idempotent overlay bind).
8. Per-stage markers in `$CIRU_ROOT/state/` (`pkg_ok`, `repo_ok`,
   `models_ok`, `dflash2_ok`, `overlay_ok`, `ready`) — written only after the
   corresponding verification passed; `launch_512k.sh` **refuses to start
   without `ready`** (and EcoHash itself skips the startup command when init
   exits non-zero — two independent gates).
- Edge behaviour: package absent → fetched or die; drive unmounted → die;
  HF unreachable → die after 3 probes; interrupted download → resumes on
  re-run; checksum failure → die immediately; container restart → init
  fast-path exits in seconds if `ready` is valid and spot-checks pass, else
  self-heals; instance recreated → drive persists, fresh container re-binds
  the overlay and skips verified downloads.

## 9. Deviations from stock CIRU serve.sh (all deliberate, all audited)

1. **Public bind**: CIRU binds `0.0.0.0:8000` inside docker and maps host
   `18753→8000`; pod-image mode binds `0.0.0.0:18753` directly (no docker).
2. **`--api-key`** (vLLM native flag) required because the endpoint is
   publicly reachable through the eco_-authenticated proxy; see §6b for the
   four-case auth model. Key stored at `$CIRU_ROOT/config/api_key` (chmod 600).
3. **Pod-image launch path**: the pod *is* the pinned image; the 20 overlay
   files are copied in (Dockerfile-equivalent, idempotent, with backups) and
   `launch_512k.sh` verifies all 20 byte-identical before serving.
4. **`--kv-cache-memory-bytes 8100000000` kept as documented** to reproduce
   the 512K receipt exactly. Optional 96 GB knobs are documented but OFF —
   only with approval, after the documented baseline is reproduced.
5. **1M preset excluded** per project instructions.

## 10. RTX PRO 6000 compatibility — unchanged analysis

CONFIRMED: CC 12.0 (GB202 family) matches the sm_120 overlay target;
96 GB > 32 GB strictly helps; nothing in the preset assumes 32 GB bounds.
ASSUMPTIONS (validated at boot): host driver ≥ 570 (r580-class for CUDA 13
userland, `VLLM_ENABLE_CUDA_COMPATIBILITY=0` in the image); Triton/FlashInfer
JIT compiles for sm_120 on this SKU; `*_sm120` kernels are arch- not
SKU-specific; ECC GDDR7 no functional impact. **CC 12.0 does not prove every
CIRU kernel runs on RTX PRO 6000** — CIRU documents only RTX 5090 — so
`verify_server.sh` requires the four `INKLING_SM120_*` init lines plus a
successful 512K serve (chat, tools, vision, >100K prefill) before declaring
success, and the first real boot validates compilation and loading.

## 11. Verification & benchmark design (audit §8)

`verify_server.sh`: ten checks (health, model ID, chat + **reasoning output**,
native tool calling, vision, **DFlash 2 runtime evidence via /metrics
spec-decode counters** — log lines alone prove only that drafting was
*requested*, NVFP4/INT8/FP8 startup evidence, >100K prefill, **opt-in
near-512K stress** (`CIRU_STRESS_512K=1`; ~490K unique tokens ≈ 7.4 GB KV
against the 8.1 GB budget)) → PASS/FAIL/WARN + `results/verify_512k.json`.

`benchmark_512k.sh`: fixed inputs (SHA-256 recorded), fixed sampling, seeded
generated prompts; B=1 decode T=0.6/0.0 **with streaming TTFT**, 4K prefill,
C=8 concurrent decode, ~120K prefill, **peak VRAM** (nvidia-smi sampler),
**spec-decode counter deltas**, full environment record (GPU, driver, torch,
vLLM, image, kernel) → JSON + Markdown. CIRU's RTX 5090 receipts are embedded
**as reference, not expectations**; nothing is extrapolated to the PRO 6000.
