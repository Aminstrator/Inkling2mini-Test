#!/usr/bin/env bash
# =============================================================================
# benchmark_512k.sh — baseline benchmark of the running 512K stack.
# Produces $RESULT_DIR/baseline_512k.json + baseline_512k.md.
#
# Measurements (project requirement, fixed inputs + recorded environment):
#   A. single-stream decode (T=0.6, code prompt, 256 tok)  -> decode tok/s
#   B. single-stream greedy decode (T=0.0, 256 tok)        -> decode tok/s
#   C. 4K-token prefill burst (unique prefix)              -> prefill tok/s
#   D. C=8 concurrent decode                               -> aggregate tok/s
#   E. ~120K long-context prefill                          -> prefill tok/s
#   TTFT measured via streaming (time to first SSE token) for A and B.
#   Peak GPU memory sampled from nvidia-smi in the background throughout.
#   DFlash 2 evidence: vllm:spec_decode counter deltas across the run.
#
# Reproducibility: fixed prompts (their SHA-256 recorded), fixed sampling
# settings, fixed seeds for generated prompts; the full environment (GPU,
# driver, torch/vllm versions, image, kernel) is written into the JSON.
#
# The embedded RTX 5090 numbers are CIRU's REFERENCE receipts, NOT
# expectations for the RTX PRO 6000 — do not treat them as targets.
# =============================================================================
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/config/ciru_env.sh"
BASE_URL="http://127.0.0.1:${PORT}"
AUTH=()
if [[ "${REQUIRE_API_KEY}" == "1" && -f "$KEY_FILE" ]]; then AUTH=(-H "Authorization: Bearer $(cat "$KEY_FILE")"); fi
mkdir -p "$RESULT_DIR" /tmp
OUT_JSON="$RESULT_DIR/baseline_512k.json"
OUT_MD="$RESULT_DIR/baseline_512k.md"
GPU_NAME=$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1 || echo "unknown")
echo "== benchmark_512k on ${GPU_NAME} =="

# ---- environment record ------------------------------------------------------
DRIVER=$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -1 || echo unknown)
VRAM=$(nvidia-smi --query-gpu=memory.total --format=csv,noheader 2>/dev/null | head -1 || echo unknown)
TORCH_V=$(python3 -c "import torch; print(torch.__version__)" 2>/dev/null || echo unknown)
VLLM_V=$(python3 -c "import vllm; print(vllm.__version__)" 2>/dev/null || echo unknown)
PY_V=$(python3 -V 2>&1 || echo unknown)

# ---- peak VRAM sampler (background, samples every 2 s) -----------------------
VRAM_LOG=/tmp/b_vram.log
: > "$VRAM_LOG"
(
  while true; do
    nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits 2>/dev/null | head -1 >> "$VRAM_LOG"
    sleep 2
  done
) &
SAMPLER_PID=$!
cleanup() { kill "$SAMPLER_PID" 2>/dev/null || true; }
trap cleanup EXIT

# ---- helpers ------------------------------------------------------------------
AUTH_VALUE=""
[[ "${REQUIRE_API_KEY:-0}" == "1" && -f "$KEY_FILE" ]] && AUTH_VALUE="$(cat "$KEY_FILE")"

req_stream_ttft() {  # req_stream_ttft <json-file> -> prints "<ttft_s> <wall_s>"
  local body="$1" t0 t1 t_ttft
  t0=$(python3 -c 'import time; print(time.time())')
  t_ttft=$(python3 - "$BASE_URL" "$body" "$AUTH_VALUE" <<'PY'
import json, sys, time, urllib.request
base, body_path, api_key = sys.argv[1], sys.argv[2], sys.argv[3]
body = open(body_path, 'rb').read()
req = urllib.request.Request(base + "/v1/chat/completions", data=body, method="POST")
req.add_header("Content-Type", "application/json")
if api_key:
    req.add_header("Authorization", "Bearer " + api_key)
t0 = time.time()
ttft = None
try:
    with urllib.request.urlopen(req, timeout=900) as r:
        for raw in r:
            line = raw.decode(errors="replace").strip()
            if line.startswith("data:") and "[DONE]" not in line and line != "data:":
                ttft = time.time() - t0
                break
except Exception:
    print("0", end=""); sys.exit()
print(f"{ttft:.3f}" if ttft is not None else "0", end="")
PY
)
  t1=$(python3 -c 'import time; print(time.time())')
  echo "$t_ttft $(python3 -c "print(f'{$t1-$t0:.3f}')")"
}
req_once() {  # req_once <outfile> <json-file> -> prints wall seconds
  local out="$1" body="$2" t0 t1
  t0=$(python3 -c 'import time; print(time.time())')
  curl -s -m 900 -o "$out" "${AUTH[@]}" "$BASE_URL/v1/chat/completions" \
    -H "Content-Type: application/json" --data @"$body"
  t1=$(python3 -c 'import time; print(time.time())')
  python3 -c "print(f'{$t1-$t0:.3f}')"
}
usage_of() { python3 -c "
import json,sys
try:
    d = json.load(open('$1'))
    u = d.get('usage', {})
    print(u.get('prompt_tokens',0), u.get('completion_tokens',0))
except Exception:
    print(0, 0)"; }
metrics_total() {  # metrics_total <grep-pattern> -> sum of counter values (or "NA")
  local pat="$1" out
  out=$(curl -s -m 10 "${AUTH[@]}" "$BASE_URL/metrics" | grep -E "^vllm:[a-z_]*${pat}" | awk '{s+=$NF} END{print s+0}' 2>/dev/null) || out=""
  [[ -z "$out" ]] && out="NA"
  echo "$out"
}

declare -A R

# spec-decode counter snapshot before the run
spec_drafts_b=$(metrics_total "num_drafts")
spec_acc_b=$(metrics_total "accepted_tokens")

# ---- A. single-stream decode, T=0.6 (streaming: TTFT) ------------------------
cat > /tmp/b_a.json <<'JSON'
{"model": "main",
 "messages": [{"role": "user", "content": "Write a lock-free C++20 SPSC ring buffer using acquire/release atomics."}],
 "temperature": 0.6, "top_p": 1.0, "max_tokens": 256,
 "stream": true, "stream_options": {"include_usage": true},
 "chat_template_kwargs": {"reasoning_effort": "low"}}
JSON
R[a_input_sha256]=$(sha256sum /tmp/b_a.json | cut -d' ' -f1)
read -r R[a_ttft_s] R[a_wall] <<< "$(req_stream_ttft /tmp/b_a.json)"
# usage from the streamed request is not captured -> one non-stream run for exact usage
sed 's/"stream": true, "stream_options": {"include_usage": true},//' /tmp/b_a.json > /tmp/b_a_ns.json
wa2=$(req_once /tmp/b_a_out.json /tmp/b_a_ns.json)
read -r pt ct <<< "$(usage_of /tmp/b_a_out.json)"
R[a_decode_tps]=$(python3 -c "print(f'{$ct/${R[a_wall]:-$wa2}:.1f}' if float('${R[a_wall]:-$wa2}')>0 else 'nan')")
R[a_ct]=$ct; R[a_pt]=$pt; R[a_wall_ns]=$wa2

# ---- B. single-stream greedy, T=0.0 (streaming: TTFT) ------------------------
cat > /tmp/b_b.json <<'JSON'
{"model": "main",
 "messages": [{"role": "user", "content": "Implement Tarjan strongly connected components in Python."}],
 "temperature": 0.0, "max_tokens": 256,
 "stream": true, "stream_options": {"include_usage": true}}
JSON
R[b_input_sha256]=$(sha256sum /tmp/b_b.json | cut -d' ' -f1)
read -r R[b_ttft_s] R[b_wall] <<< "$(req_stream_ttft /tmp/b_b.json)"
sed 's/"stream": true, "stream_options": {"include_usage": true},//' /tmp/b_b.json > /tmp/b_b_ns.json
wb2=$(req_once /tmp/b_b_out.json /tmp/b_b_ns.json)
read -r pt2 ct2 <<< "$(usage_of /tmp/b_b_out.json)"
R[b_decode_tps]=$(python3 -c "print(f'{$ct2/${R[b_wall]:-$wb2}:.1f}' if float('${R[b_wall]:-$wb2}')>0 else 'nan')")
R[b_ct]=$ct2; R[b_pt2]=$pt2; R[b_wall_ns]=$wb2

# ---- C. 4K prefill (unique prefix) -------------------------------------------
python3 - <<'PY' > /tmp/b_c.json
import json, random
random.seed(42)
words = [f"w{random.randint(0,10**9)}" for _ in range(4000)]  # ~4K unique-ish tokens
req = {"model": "main",
       "messages": [{"role": "user", "content": " ".join(words) + "\n\nReply with the single word: ok"}],
       "temperature": 0.0, "max_tokens": 8}
print(json.dumps(req))
PY
R[c_input_sha256]=$(sha256sum /tmp/b_c.json | cut -d' ' -f1)
wc=$(req_once /tmp/b_c_out.json /tmp/b_c.json)
read -r pt3 ct3 <<< "$(usage_of /tmp/b_c_out.json)"
R[c_prefill_tps]=$(python3 -c "print(f'{$pt3/$wc:.1f}' if $wc>0 else 'nan')")
R[c_prompt_tokens]=$pt3; R[c_wall]=$wc

# ---- D. C=8 concurrent decode ------------------------------------------------
python3 - <<'PY' > /tmp/b_d.json
import json
req = {"model": "main",
       "messages": [{"role": "user", "content": "Name three properties of a good hash function."}],
       "temperature": 0.0, "max_tokens": 128}
print(json.dumps(req))
PY
R[d_input_sha256]=$(sha256sum /tmp/b_d.json | cut -d' ' -f1)
t0=$(date +%s)
for i in $(seq 1 8); do
  curl -s -m 900 -o "/tmp/b_d_out_$i.json" "${AUTH[@]}" "$BASE_URL/v1/chat/completions" \
    -H "Content-Type: application/json" --data @/tmp/b_d.json &
done
wait
t1=$(date +%s)
tot=0
for i in $(seq 1 8); do read -r _ c <<< "$(usage_of /tmp/b_d_out_$i.json)"; tot=$((tot + c)); done
wd=$((t1-t0)); [[ $wd -eq 0 ]] && wd=1
R[d_c8_sum_tps]=$(python3 -c "print(f'{$tot/$wd:.1f}')")
R[d_c8_total_ct]=$tot; R[d_c8_wall]=$wd

# ---- E. ~120K long-context prefill -------------------------------------------
cp /tmp/v_longreq.json /tmp/b_e.json 2>/dev/null || {
  python3 - <<'PY' > /tmp/b_e.json
import json
para = ("The blackwell gpu architecture enables high-throughput quantized inference. " * 2600)
req = {"model": "main",
       "messages": [{"role": "user", "content": "Summarize in five words the topic of this text:\n" + para}],
       "temperature": 0.0, "max_tokens": 16}
print(json.dumps(req))
PY
}
R[e_input_sha256]=$(sha256sum /tmp/b_e.json | cut -d' ' -f1)
we=$(req_once /tmp/b_e_out.json /tmp/b_e.json)
read -r pt5 ct5 <<< "$(usage_of /tmp/b_e_out.json)"
R[e_long_prefill_tps]=$(python3 -c "print(f'{$pt5/$we:.1f}' if $we>0 else 'nan')")
R[e_prompt_tokens]=$pt5; R[e_wall]=$we

# ---- spec-decode counter deltas + peak VRAM ----------------------------------
sleep 3
spec_drafts_a=$(metrics_total "num_drafts")
spec_acc_a=$(metrics_total "accepted_tokens")
peak_vram=$(sort -n "$VRAM_LOG" 2>/dev/null | tail -1 || echo 0)
total_vram=$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null | head -1 || echo 0)

# ---- Emit results -------------------------------------------------------------
python3 - "$OUT_JSON" "$OUT_MD" <<PYEOF
import json, sys, datetime, os
out_json, out_md = sys.argv[1], sys.argv[2]
R = {k: v for k, v in {
  "a_b1_decode_t0.6_tps": "${R[a_decode_tps]}", "a_ttft_s": "${R[a_ttft_s]}", "a_wall_s": "${R[a_wall]}", "a_wall_ns_s": "${R[a_wall_ns]}",
  "a_completion_tokens": "${R[a_ct]}",
  "b_b1_decode_t0.0_tps": "${R[b_decode_tps]}", "b_ttft_s": "${R[b_ttft_s]}", "b_wall_s": "${R[b_wall]}", "b_wall_ns_s": "${R[b_wall_ns]}",
  "b_completion_tokens": "${R[b_ct]}",
  "c_4k_prefill_tps": "${R[c_prefill_tps]}", "c_prompt_tokens": "${R[c_prompt_tokens]}", "c_wall_s": "${R[c_wall]}",
  "d_c8_decode_sum_tps": "${R[d_c8_sum_tps]}", "d_total_completion_tokens": "${R[d_c8_total_ct]}", "d_wall_s": "${R[d_c8_wall]}",
  "e_120k_prefill_tps": "${R[e_long_prefill_tps]}", "e_prompt_tokens": "${R[e_prompt_tokens]}", "e_wall_s": "${R[e_wall]}"
}.items()}
doc = {
  "timestamp_utc": datetime.datetime.now(datetime.UTC).isoformat(),
  "config": "vision-512k (512K ctx, image:4, DFlash2 K=7, NVFP4 stack, p16) — documented CIRU preset",
  "environment": {
    "gpu": "${GPU_NAME}", "driver": "${DRIVER}", "vram_total_mb": "${total_vram}",
    "torch": "${TORCH_V}", "vllm": "${VLLM_V}", "python": "${PY_V}",
    "engine_image": "${IMAGE}@${IMAGE_DIGEST}", "host": os.uname().nodename, "kernel": os.uname().release
  },
  "peak_gpu_memory_mb": "${peak_vram}",
  "dflash2_counters": {
    "drafts_before": "${spec_drafts_b}", "drafts_after": "${spec_drafts_a}",
    "accepted_before": "${spec_acc_b}", "accepted_after": "${spec_acc_a}"
  },
  "input_sha256": {
    "a": "${R[a_input_sha256]}", "b": "${R[b_input_sha256]}", "c": "${R[c_input_sha256]}",
    "d": "${R[d_input_sha256]}", "e": "${R[e_input_sha256]}"
  },
  "results": R,
  "reference_rtx5090_from_ciru_readme_NOT_an_expectation": {
    "b1_mean_decode": "406.8 tok/s (T=0.0) / 400.0 tok/s (T=0.6)",
    "c64_decode": "5804.9 tok/s", "c32_4k_prefill": "15899.6 tok/s", "b1_cold_prefill_4k": "19611.6 tok/s"
  }
}
json.dump(doc, open(out_json, "w"), indent=2)
print("wrote", out_json)

md = f"""# Baseline 512K benchmark — $(date -u '+%Y-%m-%d %H:%M UTC')

| Item | Value |
|---|---|
| GPU | {GPU_NAME} (driver {DRIVER}, {VRAM} VRAM) |
| Configuration | vision-512k (512K ctx, image:4, DFlash 2 K=7, NVFP4 stack, p16) — documented CIRU preset |
| Engine | {IMAGE}@{{IMAGE_DIGEST}} · torch {TORCH_V} · vLLM {VLLM_V} |
| Peak GPU memory during run | {peak_vram} MiB / {total_vram} MiB |
| DFlash 2 counters (drafts/accepted, before -> after) | {spec_drafts_b} -> {spec_drafts_a} / {spec_acc_b} -> {spec_acc_a} |

| Metric | Value |
|---|---|
| B=1 decode (T=0.6, code prompt) | {R['a_b1_decode_t0.6_tps']} tok/s ({R['a_completion_tokens']} tok; TTFT {R['a_ttft_s']}s) |
| B=1 decode (T=0.0, code prompt) | {R['b_b1_decode_t0.0_tps']} tok/s ({R['b_completion_tokens']} tok; TTFT {R['b_ttft_s']}s) |
| TTFT single-stream (T=0.0) | {R['b_ttft_s']} s |
| 4K prefill | {R['c_4k_prefill_tps']} tok/s ({R['c_prompt_tokens']} tok in {R['c_wall']}s) |
| C=8 concurrent decode (sum) | {R['d_c8_decode_sum_tps']} tok/s ({R['d_total_completion_tokens']} tok in {R['d_wall']}s) |
| ~120K long-context prefill | {R['e_long_prefill_tps']} tok/s ({R['e_prompt_tokens']} tok in {R['e_wall']}s) |

Reference RTX 5090 numbers (CIRU README receipts — NOT expectations for this GPU):
B=1 mean 406.8 tok/s (T=0.0) / 400.0 tok/s (T=0.6); C64 5804.9 tok/s; C32 4K prefill 15899.6 tok/s.

Fixed inputs recorded by SHA-256 in {out_json}. Sampling: A T=0.6 top_p=1.0 effort=low; B/D/E greedy; C greedy.
"""
open(out_md, "w").write(md)
print("wrote", out_md)
PYEOF
echo "== benchmark done — see $OUT_MD and $OUT_JSON =="
