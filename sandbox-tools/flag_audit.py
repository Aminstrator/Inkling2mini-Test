#!/usr/bin/env python3
"""
flag_audit.py — generate the CIRU-vs-ours 512K launch comparison table.

Runs CIRU's scripts/serve.sh --dry-run (vision-512k preset) and our
launch_512k.sh --dry-run, tokenizes both vLLM argument vectors, normalizes
run-specific values (model/drafter paths, port), and emits a Markdown table
plus PASS/FAIL verdict. Run from the repository root:

    python3 sandbox-tools/flag_audit.py [path-to-CIRU-repo] > LAUNCH_FLAG_AUDIT.body.md
"""
import os
import shlex
import subprocess
import sys

REPO = sys.argv[1] if len(sys.argv) > 1 else "/home/z/my-project/Inkling-2-Mini-CIRU-512K-1M-NVFP4-KV"
DEPLOY = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")

FAKE_MODEL = "/models/target"
FAKE_DFLASH = "/models/dflash2"

# --- 1. CIRU original (docker-mode dry-run) -----------------------------------
ciru_cmd = [
    "bash", os.path.join(REPO, "scripts", "serve.sh"),
    "--preset", "vision-512k",
    "--model", FAKE_MODEL,
    "--dflash2", FAKE_DFLASH,
    "--host", "0.0.0.0",
    "--port", "8000",
    "--dry-run",
]
out = subprocess.run(ciru_cmd, capture_output=True, text=True, check=True).stdout.strip()
toks = shlex.split(out)
# tokens after the image reference are the vLLM args
img_idx = toks.index("vllm/vllm-openai:inkling-2-mini")
docker_args = toks[:img_idx]
ciru_vllm = toks[img_idx + 1:]
# extract docker env pairs (-e KEY=VAL)
ciru_env = {}
for i, t in enumerate(docker_args):
    if t == "-e":
        k, _, v = docker_args[i + 1].partition("=")
        ciru_env[k] = v

# --- 2. Ours (pod-image dry-run) ----------------------------------------------
our_cmd = ["bash", "-c", f"cd {DEPLOY} && CIRU_API_KEY=TESTKEY bash launch_512k.sh --dry-run"]
out2 = subprocess.run(our_cmd, capture_output=True, text=True, check=True).stdout.strip().splitlines()
line = [l for l in out2 if l.startswith("vllm serve")][0]
tokens = shlex.split(line)
our_vllm = tokens[2:]  # skip "vllm serve"

# --- 3. Ours env (from ciru_env.sh exports) — parse the script for exports ----
import re
env_src = open(os.path.join(DEPLOY, "launch_512k.sh")).read() + open(os.path.join(DEPLOY, "config", "ciru_env.sh")).read()
our_env = {}
for m in re.finditer(r'export\s+(INKLING_SM120_\w+|TORCH_CUDA_ARCH_LIST|HF_HUB_OFFLINE|VLLM_NO_USAGE_STATS)=([^\s]+)', env_src):
    our_env[m.group(1)] = m.group(2)

# --- 4. Normalize + align -------------------------------------------------------
def normalize(args, port, dflash):
    out, i = [], 0
    while i < len(args):
        a = args[i]
        if a == FAKE_MODEL or (a.startswith("/") and i == 0):
            out.append("<MODEL_DIR>")
        elif a == FAKE_DFLASH:
            out.append("<DFLASH2_DIR>")
        elif a == port:
            out.append("<PORT>")
        else:
            out.append(a)
        i += 1
    return out

def to_dict(args):
    """ordered list of (flag, value-or-None)"""
    d, i = [], 0
    while i < len(args):
        a = args[i]
        if a.startswith("--"):
            if i + 1 < len(args) and not args[i + 1].startswith("--"):
                d.append((a, args[i + 1])); i += 2
            else:
                d.append((a, None)); i += 1
        else:
            d.append((a, None)); i += 1
    return d

ciru_n = normalize(ciru_vllm, "8000", FAKE_DFLASH)
our_n = normalize(our_vllm, "18753", None)
ciru_d = to_dict(ciru_n)
our_d = to_dict(our_n)

# positional model dir: first token
def fix_model(d):
    if d and d[0][0] != "<MODEL_DIR>":
        d = [("<MODEL_DIR>", d[0][0])] + d[1:]
    else:
        d = [("<MODEL_DIR>", "<MODEL_DIR>")] + d[1:]
    return d
ciru_d = fix_model(ciru_d)
our_d = fix_model(our_d)

# expand spec-config JSON into normalized form (drafter path differs by design)
def norm_val(v):
    if v is None:
        return None
    v = v.replace(FAKE_DFLASH, "<DFLASH2_DIR>")
    import re
    v = re.sub(r'"model":"[^"]*"', '"model":"<DFLASH2_DIR>"', v)
    return v

ciru_map = {f: norm_val(v) for f, v in ciru_d}
our_map = {f: norm_val(v) for f, v in our_d}
all_flags = [f for f, _ in ciru_d] + [f for f, _ in our_d]
seen, ordered = set(), []
for f in all_flags:
    if f not in seen:
        seen.add(f); ordered.append(f)

print("| Setting (vLLM arg) | CIRU `vision-512k` @ dff576e | Our `launch_512k.sh` | Identical? |")
print("|---|---|---|---|")
identical = True
for f in ordered:
    c, o = ciru_map.get(f, "— (absent)"), our_map.get(f, "— (absent)")
    same = "— (absent)" not in (c, o) and c == o
    if not same:
        identical = False
    cs = "`%s`" % c if c is not None else "(flag only)"
    os_ = "`%s`" % o if o is not None else "(flag only)"
    mark = "YES" if same else "NO"
    print(f"| {f} | {cs} | {os_} | {mark} |")

print()
print("| Engine environment variable | CIRU serve.sh (docker -e) | Our launch_512k.sh | Identical? |")
print("|---|---|---|---|")
for k in sorted(set(ciru_env) | set(our_env)):
    c, o = ciru_env.get(k), our_env.get(k)
    mark = "YES" if c == o and c is not None else "NO"
    print(f"| {k} | {c} | {o} | {mark} |")
    if c != o:
        identical = False
print()
print(f"VERDICT: {'ALL ENGINE FLAGS AND ENV IDENTICAL' if identical else 'DIFFERENCES FOUND — see rows marked NO above'}")
print()
print("Documented intentional differences (not vLLM flags):")
print("- Host/port: CIRU serves 0.0.0.0:8000 inside docker and maps host 18753→8000 (`-p 18753:8000`);")
print("  pod-image mode has no docker mapping, so the same vLLM flags bind 0.0.0.0:18753 directly.")
print("- Model/drafter paths: /models/target and /models/dflash2 (docker bind-mounts) become the")
print("  cloud-drive paths $TARGET_MODEL_DIR and $DFLASH2_DIR on EcoHash.")
print("- --api-key: added (vLLM native flag) because the API binds a public interface; see DEPLOYMENT_NOTES §6.")
