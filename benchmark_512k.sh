#!/usr/bin/env bash
# =============================================================================
# benchmark_512k.sh — baseline benchmark of the running 512K stack.
# Produces $RESULT_DIR/baseline_512k.json + baseline_512k.md.
# Measurements (subset of CIRU's receipt suite, adapted to a single host):
#   A. B=1 real-prompt decode (T=0.6, 256 tok, code prompt)  -> decode tok/s
#   B. B=1 greedy short decode (T=0.0)                       -> decode tok/s
#   C. 4K-token prefill burst (unique prefix)                -> prefill tok/s, TTFT proxy
#   D. C=8 concurrent decode                                 -> aggregate tok/s
#   E. ~120K long-context prefill                            -> prefill tok/s
# =============================================================================
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/config/ciru_env.sh"
BASE_URL="http://127.0.0.1:${PORT}"
AUTH=()
if [[ "${REQUIRE_API_KEY}" == "1" && -f "$KEY_FILE" ]]; then AUTH=(-H "Authorization: Bearer $(cat "$KEY_FILE")"); fi
OUT_JSON="$RESULT_DIR/baseline_512k.json"
OUT_MD="$RESULT_DIR/baseline_512k.md"
GPU_NAME=$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1 || echo "unknown")
echo "== benchmark_512k on ${GPU_NAME} =="

# ---- helpers ----------------------------------------------------------------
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

declare -A R

# ---- A. single-stream decode, T=0.6 ----------------------------------------
cat > /tmp/b_a.json <<'JSON'
{"model": "main",
 "messages": [{"role": "user", "content": "Write a lock-free C++20 SPSC ring buffer using acquire/release atomics."}],
 "temperature": 0.6, "top_p": 1.0, "max_tokens": 256,
 "chat_template_kwargs": {"reasoning_effort": "low"}}
JSON
wa=$(req_once /tmp/b_a_out.json /tmp/b_a.json)
read -r pt ct <<< "$(usage_of /tmp/b_a_out.json)"
R[a_decode_tps]=$(python3 -c "print(f'{$ct/$wa:.1f}' if $wa>0 else 'nan')")
R[a_wall]=$wa; R[a_ct]=$ct

# ---- B. single-stream greedy, T=0.0 ----------------------------------------
cat > /tmp/b_b.json <<'JSON'
{"model": "main",
 "messages": [{"role": "user", "content": "Implement Tarjan strongly connected components in Python."}],
 "temperature": 0.0, "max_tokens": 256}
JSON
wb=$(req_once /tmp/b_b_out.json /tmp/b_b.json)
read -r pt2 ct2 <<< "$(usage_of /tmp/b_b_out.json)"
R[b_decode_tps]=$(python3 -c "print(f'{$ct2/$wb:.1f}' if $wb>0 else 'nan')")
R[b_wall]=$wb; R[b_ct]=$ct2

# ---- C. 4K prefill (unique prefix) ------------------------------------------
python3 - <<'PY' > /tmp/b_c.json
import json, random
random.seed(42)
words = [f"w{random.randint(0,10**9)}" for _ in range(4000)]  # ~4K unique-ish tokens
req = {"model": "main",
       "messages": [{"role": "user", "content": " ".join(words) + "\n\nReply with the single word: ok"}],
       "temperature": 0.0, "max_tokens": 8}
print(json.dumps(req))
PY
wc=$(req_once /tmp/b_c_out.json /tmp/b_c.json)
read -r pt3 ct3 <<< "$(usage_of /tmp/b_c_out.json)"
R[c_prefill_tps]=$(python3 -c "print(f'{$pt3/$wc:.1f}' if $wc>0 else 'nan')")
R[c_prompt_tokens]=$pt3; R[c_wall]=$wc

# ---- D. C=8 concurrent decode ----------------------------------------------
python3 - <<'PY' > /tmp/b_d.json
import json
req = {"model": "main",
       "messages": [{"role": "user", "content": "Name three properties of a good hash function."}],
       "temperature": 0.0, "max_tokens": 128}
print(json.dumps(req))
PY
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

# ---- E. ~120K long-context prefill ------------------------------------------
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
we=$(req_once /tmp/b_e_out.json /tmp/b_e.json)
read -r pt5 ct5 <<< "$(usage_of /tmp/b_e_out.json)"
R[e_long_prefill_tps]=$(python3 -c "print(f'{$pt5/$we:.1f}' if $we>0 else 'nan')")
R[e_prompt_tokens]=$pt5; R[e_wall]=$we

# ---- Emit results -----------------------------------------------------------
python3 - "$OUT_JSON" "$GPU_NAME" "$PORT" <<PY
import json, sys, datetime
out, gpu, port = sys.argv[1], sys.argv[2], sys.argv[3]
R = {k: v for k, v in {
  "a_b1_decode_t0.6_tps": "${R[a_decode_tps]}", "a_wall_s": "${R[a_wall]}", "a_completion_tokens": "${R[a_ct]}",
  "b_b1_decode_t0.0_tps": "${R[b_decode_tps]}", "b_wall_s": "${R[b_wall]}", "b_completion_tokens": "${R[b_ct]}",
  "c_4k_prefill_tps": "${R[c_prefill_tps]}", "c_prompt_tokens": "${R[c_prompt_tokens]}", "c_wall_s": "${R[c_wall]}",
  "d_c8_decode_sum_tps": "${R[d_c8_sum_tps]}", "d_total_completion_tokens": "${R[d_c8_total_ct]}", "d_wall_s": "${R[d_c8_wall]}",
  "e_120k_prefill_tps": "${R[e_long_prefill_tps]}", "e_prompt_tokens": "${R[e_prompt_tokens]}", "e_wall_s": "${R[e_wall]}"
}.items()}
doc = {
  "timestamp_utc": datetime.datetime.utcnow().isoformat() + "Z",
  "gpu": gpu, "port": port,
  "config": "vision-512k (512K ctx, image:4, DFlash2 K=7, NVFP4 stack, p16)",
  "results": R,
  "reference_rtx5090_b1_mean": "406.8 tok/s (T=0.0) / 400.0 tok/s (T=0.6) from CIRU README"
}
json.dump(doc, open(out, "w"), indent=2)
print("wrote", out)
PY

{
  echo "# Baseline 512K benchmark — $(date -u '+%Y-%m-%d %H:%M UTC')"
  echo
  echo "| GPU | ${GPU_NAME} |"
  echo "| Configuration | vision-512k (512K ctx, image:4, DFlash 2 K=7, NVFP4 stack, p16) |"
  echo
  echo "| Metric | Value |"
  echo "|---|---|"
  echo "| B=1 decode (T=0.6, code prompt) | ${R[a_decode_tps]} tok/s (${R[a_ct]} tok in ${R[a_wall]}s) |"
  echo "| B=1 decode (T=0.0, code prompt) | ${R[b_decode_tps]} tok/s (${R[b_ct]} tok in ${R[b_wall]}s) |"
  echo "| 4K prefill | ${R[c_prefill_tps]} tok/s (${R[c_prompt_tokens]} tok in ${R[c_wall]}s) |"
  echo "| C=8 concurrent decode (sum) | ${R[d_c8_sum_tps]} tok/s (${R[d_c8_total_ct]} tok in ${R[d_c8_wall]}s) |"
  echo "| ~120K long-context prefill | ${R[e_long_prefill_tps]} tok/s (${R[e_prompt_tokens]} tok in ${R[e_wall]}s) |"
} > "$OUT_MD"
echo "wrote $OUT_MD"
echo "== benchmark done — see $OUT_MD =="
