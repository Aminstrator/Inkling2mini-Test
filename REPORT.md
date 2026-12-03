# CIRU Inkling-2-Mini → EcoHash RTX PRO 6000 96 GB — Deployment Report (v2, post-audit)

**Date:** 2026-12-03 · **Prepared in:** autonomous deployment-engineer sandbox (Debian 13, no GPU, no Docker, no root) · **Status: preparation complete after full technical audit — awaiting EcoHash instance launch.**

This is the audited version of the report. The original phase-by-phase
history (preparation, first push) is in git history; this document reflects
the corrections applied during the technical audit and separates
**confirmed facts** from **assumptions** throughout. Deep detail:
[DEPLOYMENT_NOTES.md](DEPLOYMENT_NOTES.md); generated engine-command audit:
[LAUNCH_FLAG_AUDIT.md](LAUNCH_FLAG_AUDIT.md).

---

## 1. Corrections applied during the audit (summary)

| Area | Before | After (this version) |
|---|---|---|
| SSH | "treat SSH as likely-but-unverified; paramiko ready" | **Registry forensics prove the pinned image contains no sshd** (113 history entries, zero ssh-related commands). EcoHash SSH cannot become ready on it. Derived SSH image (`Dockerfile.ecohash-ssh` + entrypoint dispatch + GitHub Actions → GHCR) is the fix; browser terminal confirmed console-only, non-automatable |
| Authentication | mixed vLLM `--api-key` with `eco_` bearer discussion | Clear model: raw GPU instance exposes **one** port via the eco_-authenticated service proxy `https://api.ecohash.com/gpu-instances/{id}/service/` (`service_port: 18753`); header-forwarding behaviour is undocumented → four-case live test at first boot; vLLM auth **stays on** until then; no unauthenticated path exists in the docs |
| Storage | "30 GB Cloud Drive ≈ $3/mo" | **Wrong** — EcoHash API accepts fixed tiers only (50/100/200/300/400/500 GB). Recommended **50 GB ≈ $5/mo**; ~21 GB is the hard minimum for models+headroom |
| Init script | `init_script_64k.sh` could download 19 GB before discovering missing launch scripts; soft-failed on missing package | `ecohash_init.sh` (renamed): strict mode, /workspace mount guard, **pinned GitHub commit archive** (SHA-256 verified) with manual-tarball fallback, required-scripts check **before** any download, HF probe, resume-safe downloads, checksum gates (bundle manifests + drafter byte-size), per-stage markers, **READY gate that makes `launch_512k.sh` refuse to start** without successful preparation |
| Launch flags | eyeballed as identical | **Generated, token-by-token audit** (`LAUNCH_FLAG_AUDIT.md`): every vLLM flag + engine env identical to `vision-512k` @ `dff576e`; only documented differences: direct `0.0.0.0:18753` bind (replaces docker port-map), `--api-key` |
| Verification | 7 checks | 10 checks incl. reasoning output, DFlash 2 **runtime** evidence via `/metrics` spec-decode counters, opt-in near-512K stress (~490K tokens, documented memory needs) |
| Benchmark | 5 measurements | 7+ metrics incl. **streaming TTFT**, **peak VRAM**, spec-decode counter deltas, full environment record, input SHA-256s; RTX 5090 numbers labelled *reference, not expectation* |
| Preflight | GPU/disk/network basics | Hard-vs-warning taxonomy: PyTorch CUDA availability + CC, driver/CUDA-13 note, vLLM version, Inkling2 anchors, **all 20 overlay files byte-compared**, /workspace mount check, HF + Docker Hub + codeload reachability, bundle/drafter integrity, mode verdict |

## 2. Sandbox capabilities (Phase 1 — CONFIRMED)

Debian 13, x86_64, 2 vCPU / 4.1 GiB RAM / 8.0 GiB free disk. No GPU, no
Docker, no root. GitHub/codeload/PyPI/Docker-Hub reachable; Hugging Face
HTTP-429 from this IP (irrelevant: downloads happen on EcoHash). SSH via
paramiko 5.1.0 (port-22 banner handshake re-verified). `/home/z/my-project/`
persists across restarts (demonstrated).

## 3. Repository inspection (Phase 3 — CONFIRMED)

- CIRU repo @ `dff576e1fe1e609866fb21d6f1c1e2e276e3485f` ("Blackwell Edition
  v3"); all 30 files match `MANIFEST.sha256`; snapshot bundled + browsable in
  `reference/ciru-repo/` (upstream contents untouched).
- Documented `vision-512k` preset constants (verbatim in
  `config/ciru_env.sh`): 524288 ctx, `{"image":4}`, DFlash 2 K=7 probabilistic,
  8.1 GB fp8 KV, inkling parsers, p16/2048, cudagraph sizes [1..128], the four
  `INKLING_SM120_*` envs + `TORCH_CUDA_ARCH_LIST=12.0`.
- Artifacts verified: engine image digest == Dockerfile pin (CUDA 13.0.3,
  Python 3.14, NCCL 2.31.2, root, `/vllm-workspace`); bundle ~18.3 GB;
  drafter 494,983,424 B. Quantizer skipped per INSTALL.md (pre-quantized path).

## 4. Image forensics (audit §2 answer)

Pinned image config via registry API: `ENTRYPOINT ["vllm","serve"]`, no CMD,
**no sshd** (see DEPLOYMENT_NOTES §5a for the full argument). Consequences:
1. EcoHash SSH (`ssh_enabled: true` → `ssh_ready`) cannot work on this image.
2. Entrypoint-vs-startup-command interaction is undocumented → live-verify;
   our derived image sidesteps it with a dispatch entrypoint either way.

## 5. SSH resolution (audit §2 deliverables)

- **Derived image** (Option A): `Dockerfile.ecohash-ssh` = digest-pinned base
  + `openssh-server tmux` + key-only sshd_config + `docker/ecohash-entrypoint.sh`
  (preserves `vllm serve` semantics; executes platform boot commands directly;
  optional `ECOHASH_SSH_AUTOSTART=1`). Built by
  `docker/build-ssh-image.yml` →
  `ghcr.io/aminstrator/inkling2-ecohash-ssh:c2dc759f-ssh`. Nothing vLLM/CUDA/
  Python rebuilt; CIRU docker-mode compatibility preserved inside the wrapper.
- **Verified without GPU/Docker:** base digest + config provenance (registry
  API), bash -n on the entrypoint, YAML syntax, dispatch-logic review; the
  workflow itself adds a CPU-only `vllm --help` smoke run.
- **Option B:** browser terminal works on any image but is documented as
  "cannot be automated or accessed outside the console" → **not autonomous
  from Z AI**; it is the user's manual fallback.
- Private key stays in the sandbox; only the public key below is shared:

```
ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILwn29sk/3fVSmFQ/PQI5gcIhjIYdk8YbOatxs2IJ9Py ciru-inkling2-ecohash-deploy
```

## 6. Authentication (audit §3 deliverables)

Exact network path, the four-case live-test matrix, and the client recipes
are in DEPLOYMENT_NOTES §6. One-paragraph summary: the only documented public
path to the container is EcoHash's eco_-authenticated service proxy for the
single `service_port`; header-forwarding behaviour is undocumented, so the
first-boot curl matrix decides between "vLLM key" and "platform key" as the
client-facing credential; vLLM `--api-key` stays enabled meanwhile, and no
configuration ever exposes an unauthenticated server.

## 7. Storage (audit §5 answer)

Fixed tiers 50/100/200/300/400/500 GB (API-enforced); recommendation **50 GB
≈ $5/mo at `/workspace`**; ~21 GB hard minimum for models + caches + logs;
400 GiB instance scratch is ephemeral and never used for checkpoints. All
"30 GB" statements removed from the repo.

## 8. Deployment phases

- **Phase 8 readiness**: `preflight_check.sh` (hard/warn split, PyTorch CUDA,
  overlays, integrity, connectivity, mode verdict) → `setup_environment.sh`
  (mode detection, base-tree verification) → `download_models.sh` (probe,
  resume, checksums, markers) → `prepare_ciru.sh` (idempotent overlay bind +
  import smoke test) → `launch_512k.sh` (READY-gated, exact preset) →
  `verify_server.sh` (10 checks + JSON) → `benchmark_512k.sh` (reproducible
  receipts). `ssh_deploy.py` drives everything remotely once SSH exists
  (host-key pinning supported).
- **Guardrails unchanged**: no instance launch, no purchases, no 1M
  experiment, no engine/model/drafter changes, no silent optimization of the
  96 GB configuration until the documented 512K baseline is reproduced.

## 9. What is confirmed vs. assumed (honest ledger)

**Confirmed in the sandbox / from registries & docs:** repo integrity; image
digest, config, entrypoint, sshd absence; preset constants; EcoHash tiers,
pricing model, service-URL + auth basics, init contract, browser-terminal
limits; RTX PRO 6000 = CC 12.0 GB202 (public NVIDIA data); our scripts' syntax
and failure-handling (simulated locally); flag equality with CIRU.

**Assumptions / first-boot questions:** host driver r580-class for CUDA 13
userland (image has `VLLM_ENABLE_CUDA_COMPATIBILITY=0`); Triton/FlashInfer
JIT + `*_sm120` kernels compile and run on RTX PRO 6000 (CIRU documents only
RTX 5090); EcoHash sshSetup handshake works with the derived image; proxy
header-forwarding case (§6 matrix); GHCR pull visibility; apt layer inside
the derived image (covered by the Actions build log). None of these can be
closed without the instance — the package is built to surface them fast and
cheaply at boot.
