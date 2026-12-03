#!/usr/bin/env bash
# =============================================================================
# verify_server.sh — end-to-end verification of the running 512K stack.
#
# Checks (project requirement):
#   1. server health                          6. vision input with an image
#   2. correct served model ID                7. DFlash 2 actually enabled
#   3. basic text generation                  8. NVFP4/FP8 startup evidence
#   4. reasoning output                       9. long-context prefill >100K
#   5. native tool calling                   10. near-512K stress (OPT-IN:
#                                              CIRU_STRESS_512K=1 — needs the
#                                              KV budget headroom documented
#                                              in DEPLOYMENT_NOTES §8)
#
# Each check prints [PASS]/[FAIL]/[WARN]; a machine-readable summary is
# written to $RESULT_DIR/verify_512k.json. Exit status = number of FAILs.
#
# DFlash 2 evidence comes from two independent sources:
#   a) the startup log (speculative-config echo) — evidence it was REQUESTED;
#   b) vLLM's /metrics spec-decode counters (vllm:spec_decode_num_accepted...
#      / num_drafts...) with a non-zero delta after a generation — evidence
#      it is ACTUALLY running. If /metrics is not exposed, we say so (WARN),
#      we do not fabricate.
# =============================================================================
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/config/ciru_env.sh"
BASE_URL="http://127.0.0.1:${PORT}"
AUTH=()
if [[ "${REQUIRE_API_KEY}" == "1" && -f "$KEY_FILE" ]]; then
  AUTH=(-H "Authorization: Bearer $(cat "$KEY_FILE")")
fi
mkdir -p "$RESULT_DIR" /tmp
JSON_OUT="$RESULT_DIR/verify_512k.json"
: > /tmp/vr_json_lines

PASS=0; FAIL=0
ok()  { echo "  [PASS] $*"; PASS=$((PASS+1)); echo "\"check\": \"PASS: $*\"" >> /tmp/vr_json_lines; }
bad() { echo "  [FAIL] $*"; FAIL=$((FAIL+1)); echo "\"check\": \"FAIL: $*\"" >> /tmp/vr_json_lines; }
warn(){ echo "  [WARN] $*"; WARN=$((WARN+1)); echo "\"check\": \"WARN: $*\"" >> /tmp/vr_json_lines; }
log() { echo "  [....] $*"; }

# --- helpers -------------------------------------------------------------------
metric() {  # metric <name-substring> -> prints "name value" lines from /metrics
  curl -s -m 10 "${AUTH[@]}" "$BASE_URL/metrics" | grep -E '^vllm:[a-z_]*'"$1" | awk '{print $1, $NF}'
}

# --- 1. Health -----------------------------------------------------------------
echo "-- 1. health --"
code=""
for i in $(seq 1 90); do
  code=$(curl -s -o /dev/null -m 5 -w "%{http_code}" "${AUTH[@]}" "$BASE_URL/health" || true)
  [[ "$code" == "200" ]] && break
  sleep 5
done
[[ "$code" == "200" ]] && ok "/health 200" || { bad "/health not reachable (HTTP ${code:-none}) — is the server up?"; exit 1; }

# --- 2. Served model ------------------------------------------------------------
echo "-- 2. served model --"
models_json=$(curl -s -m 10 "${AUTH[@]}" "$BASE_URL/v1/models")
echo "$models_json" | python3 -c "
import json,sys
d = json.load(sys.stdin)
ids = [m['id'] for m in d.get('data', [])]
sys.exit(0 if '${SERVED_NAME}' in ids else 1)
" && ok "/v1/models serves '${SERVED_NAME}'" || bad "served model id mismatch: $models_json"

# --- 3. Startup-log evidence: DFlash2 requested, NVFP4/FP8 stack, 512K ----------
echo "-- 3. startup-log evidence --"
LOG_FILE="$LOG_DIR/serve_512k.log"
[[ -f "$LOG_FILE" ]] || LOG_FILE="$LOG_DIR/serve.log"
grep_l() { grep -a -m1 "$1" "$LOG_FILE" 2>/dev/null; }
if [[ -f "$LOG_FILE" ]]; then
  if grep_l "max_model_len=524288" >/dev/null; then ok "max_model_len 524288 (512K) present in logs"; else bad "512K max_model_len not found in logs"; fi
  if grep_l "num_speculative_tokens.*7\|method.*dflash" >/dev/null; then ok "DFlash 2 speculative config present in logs (requested)"; else bad "DFlash 2 not present in logs"; fi
  if grep_l "INKLING_SM120_NVFP4_KV\|NVFP4 KV\|nvfp4" >/dev/null; then ok "NVFP4 KV evidence in logs"; else bad "no NVFP4 evidence in logs"; fi
  if grep_l "INT8 lm_head\|INKLING_SM120_INT8_LM_HEAD" >/dev/null; then ok "INT8 lm_head evidence in logs"; else warn "INT8 lm_head line not in logs (non-fatal; verify with engine logs)"; fi
  if grep_l "FP8.*attention\|INKLING_SM120_FP8_ATTN" >/dev/null; then ok "FP8 attention evidence in logs"; else warn "FP8 attention line not in logs (non-fatal)"; fi
else
  warn "no local serve log found (docker-mode: check 'docker logs ciru-inkling2-bw-vision-512k')"
fi

# --- 4. Chat completion + reasoning output (documented sampling) -----------------
echo "-- 4. chat completion + reasoning (T=0.6, top_p=1.0, effort low) --"
chat_code=$(curl -s -o /tmp/v_chat.json -m 180 -w "%{http_code}" "${AUTH[@]}" "$BASE_URL/v1/chat/completions" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "'"${SERVED_NAME}"'",
    "messages": [{"role": "user", "content": "Implement Tarjan strongly connected components in Python."}],
    "temperature": 0.6, "top_p": 1.0,
    "chat_template_kwargs": {"reasoning_effort": "low"}
  }')
python3 -c "
import json,sys
try:
    d = json.load(open('/tmp/v_chat.json'))
    m = d['choices'][0]['message']
    c = m.get('content') or ''
    r = m.get('reasoning_content') or m.get('reasoning') or ''
    sys.exit(0 if (len(c) > 20 and len(r) > 0) else 2 if len(c) > 20 else 1)
except Exception:
    sys.exit(1)
"; vrc=$?
case "$vrc" in
  0) ok "chat completion 200, content + separate reasoning_content returned" ;;
  2) warn "chat completion OK but no reasoning_content field — reasoning parser output shape differs; inspect /tmp/v_chat.json" ;;
  *) bad "chat completion failed (HTTP $chat_code) — see /tmp/v_chat.json" ;;
esac

# --- 5. Native tool calling ------------------------------------------------------
echo "-- 5. native tool calling --"
code=$(curl -s -o /tmp/v_tools.json -m 120 -w "%{http_code}" "${AUTH[@]}" "$BASE_URL/v1/chat/completions" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "'"${SERVED_NAME}"'",
    "messages": [{"role": "user", "content": "What is the weather in Tokyo right now? Use the tool."}],
    "temperature": 0.0,
    "tools": [{"type": "function", "function": {"name": "get_weather",
      "description": "Get current weather for a city",
      "parameters": {"type": "object", "properties": {"city": {"type": "string"}}, "required": ["city"]}}}],
    "tool_choice": "auto"
  }')
python3 -c "
import json,sys
d = json.load(open('/tmp/v_tools.json'))
msg = d['choices'][0]['message']
sys.exit(0 if msg.get('tool_calls') else 1)
" && ok "tool_calls returned" || bad "no tool_calls in response (HTTP $code) — see /tmp/v_tools.json"

# --- 6. Vision (image:4 limit) ---------------------------------------------------
echo "-- 6. vision (image:4) --"
code=$(curl -s -o /tmp/v_vision.json -m 180 -w "%{http_code}" "${AUTH[@]}" "$BASE_URL/v1/chat/completions" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "'"${SERVED_NAME}"'",
    "messages": [{"role": "user", "content": [
      {"type": "image_url", "image_url": {"url": "https://upload.wikimedia.org/wikipedia/commons/thumb/3/3a/Cat03.jpg/640px-Cat03.jpg"}},
      {"type": "text", "text": "In one sentence, what animal is this?"}
    ]}],
    "temperature": 0.0
  }')
python3 -c "
import json,sys
d = json.load(open('/tmp/v_vision.json'))
c = (d['choices'][0]['message'].get('content') or '')
sys.exit(0 if len(c) > 5 else 1)
" && ok "vision request answered" || bad "vision request failed (HTTP $code) — see /tmp/v_vision.json"

# --- 7. DFlash 2 actually running (spec-decode counters) -------------------------
echo "-- 7. DFlash 2 runtime evidence (/metrics spec-decode counters) --"
m_before=$(mktemp); curl -s -m 10 "${AUTH[@]}" "$BASE_URL/metrics" | grep -E '^vllm:spec_decode' > "$m_before" || true
curl -s -o /tmp/v_gen2.json -m 120 "${AUTH[@]}" "$BASE_URL/v1/chat/completions" \
  -H "Content-Type: application/json" \
  -d '{"model": "'"${SERVED_NAME}"'", "messages": [{"role": "user", "content": "Write 200 words about KV caches."}], "temperature": 0.0, "max_tokens": 200}'
m_after=$(mktemp); curl -s -m 10 "${AUTH[@]}" "$BASE_URL/metrics" | grep -E '^vllm:spec_decode' > "$m_after" || true
if [[ -s "$m_after" ]]; then
  # total accepted-token counter delta across all spec-decode counter lines
  acc_b=$(awk '{s+=$NF} END{print s+0}' <(grep -E 'accepted_tokens' "$m_before") 2>/dev/null || echo 0)
  acc_a=$(awk '{s+=$NF} END{print s+0}' <(grep -E 'accepted_tokens' "$m_after") 2>/dev/null || echo 0)
  if python3 -c "import sys; sys.exit(0 if float('${acc_a:-0}') > float('${acc_b:-0}') else 1)"; then
    ok "spec-decode accepted-token counter advanced (DFlash 2 drafting is live)"
  else
    warn "spec-decode counters present but accepted-token delta is 0 — drafting may not be engaging; compare full counters below"
    diff "$m_before" "$m_after" | head -10 || true
  fi
else
  warn "/metrics has no vllm:spec_decode counters (or /metrics not exposed) — falling back to log evidence only; check startup log line above"
fi
rm -f "$m_before" "$m_after"

# --- 8. Long-context prefill (>= 120K tokens) ------------------------------------
echo "-- 8. long-context prefill (~120K tokens) --"
python3 - <<'PY' > /tmp/v_longreq.json
import json
para = ("The blackwell gpu architecture enables high-throughput quantized inference. " * 2600)  # ~120K tokens
req = {
    "model": "main",
    "messages": [{"role": "user", "content": "Summarize in five words the topic of this text:\n" + para}],
    "temperature": 0.0, "max_tokens": 16
}
print(json.dumps(req))
PY
t0=$(date +%s)
code=$(curl -s -o /tmp/v_long.json -m 900 -w "%{http_code}" "${AUTH[@]}" "$BASE_URL/v1/chat/completions" \
  -H "Content-Type: application/json" --data @/tmp/v_longreq.json)
t1=$(date +%s)
python3 -c "
import json,sys
d = json.load(open('/tmp/v_long.json'))
u = d.get('usage', {})
sys.exit(0 if u.get('prompt_tokens', 0) > 100000 else 1)
" && ok "long-context prefill OK (prompt_tokens>100K, $((t1-t0))s wall)" || bad "long-context test failed (HTTP $code) — see /tmp/v_long.json"

# --- 9. Near-512K stress test (OPT-IN) -------------------------------------------
echo "-- 9. near-512K stress test (opt-in: CIRU_STRESS_512K=1) --"
if [[ "${CIRU_STRESS_512K:-0}" == "1" ]]; then
  # ~490K tokens: repeats of a 12-word sentence (~2.9 MB JSON payload).
  # Memory: with the documented KV budget (8.1 GB fp8, ~15.2 KB/token) a 490K
  # prefill needs ~7.4 GB of KV — fits, but prefix caching must NOT let a
  # previous 120K request shortcut this; unique random filler is included.
  log "building ~490K-token unique request (~3 MB) — this can take several minutes to prefill"
  python3 - <<'PY' > /tmp/v_512req.json
import json, random
random.seed(20260512)
words = [f"w{random.randint(0,10**12)}" for _ in range(40000)]
para = " ".join(words) + " " + ("quantized inference on blackwell gddr7 is fast. " * 20000)
req = {"model": "main",
       "messages": [{"role": "user", "content": "Reply with the single word: ok\n\n" + para}],
       "temperature": 0.0, "max_tokens": 8}
print(json.dumps(req))
PY
  t0=$(date +%s)
  code=$(curl -s -o /tmp/v_512.json -m 1800 -w "%{http_code}" "${AUTH[@]}" "$BASE_URL/v1/chat/completions" \
    -H "Content-Type: application/json" --data @/tmp/v_512req.json)
  t1=$(date +%s)
  python3 -c "
import json,sys
d = json.load(open('/tmp/v_512.json'))
u = d.get('usage', {})
sys.exit(0 if u.get('prompt_tokens', 0) > 450000 else 1)
" && ok "near-512K request OK (prompt_tokens=$(python3 -c "import json;print(json.load(open('/tmp/v_512.json'))['usage']['prompt_tokens'])"), $((t1-t0))s wall)" \
    || bad "near-512K request failed (HTTP $code) — see /tmp/v_512.json (KV budget or context limit)"
else
  warn "near-512K stress test SKIPPED (set CIRU_STRESS_512K=1 to run; adds minutes and ~7.4 GB KV)"
fi

# --- summary ---------------------------------------------------------------------
echo "=============================================================="
echo " verify_server: $PASS passed, $FAIL failed, $WARN warnings"
echo "=============================================================="
python3 - "$JSON_OUT" "$PASS" "$FAIL" "$WARN" <<'PY'
import json, sys, datetime, os
out, p, f, w = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
checks = []
for line in open('/tmp/vr_json_lines'):
    line = line.strip()
    if line.startswith('"check"'):
        checks.append(line.split('"check": "', 1)[1].rstrip('",'))
doc = {
    "timestamp_utc": datetime.datetime.now(datetime.UTC).isoformat(),
    "served_name": os.environ.get("SERVED_NAME", "main"),
    "port": os.environ.get("PORT", "18753"),
    "summary": {"pass": p, "fail": f, "warn": w},
    "checks": checks,
}
json.dump(doc, open(out, "w"), indent=2)
print("wrote", out)
PY
[[ $FAIL -eq 0 ]] || exit 1
