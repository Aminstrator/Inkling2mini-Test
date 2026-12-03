#!/usr/bin/env bash
# =============================================================================
# verify_server.sh — end-to-end verification of the running 512K stack.
# Checks: health, served model, sampling, tool calling, vision (image:4),
# DFlash 2 / NVFP4 / context-length evidence from startup logs, and a
# long-context prefill test. Prints PASS/FAIL per check and a final summary.
# =============================================================================
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/config/ciru_env.sh"
BASE_URL="http://127.0.0.1:${PORT}"
AUTH=()
if [[ "${REQUIRE_API_KEY}" == "1" && -f "$KEY_FILE" ]]; then
  AUTH=(-H "Authorization: Bearer $(cat "$KEY_FILE")")
fi

PASS=0; FAIL=0
ok()  { echo "  [PASS] $*"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $*"; FAIL=$((FAIL+1)); }
log() { echo "  [....] $*"; }

# --- 1. Health ---------------------------------------------------------------
echo "-- 1. health --"
for i in $(seq 1 90); do
  code=$(curl -s -o /dev/null -m 5 -w "%{http_code}" "${AUTH[@]}" "$BASE_URL/health" || true)
  [[ "$code" == "200" ]] && break
  sleep 5
done
[[ "$code" == "200" ]] && ok "/health 200" || { bad "/health not reachable (HTTP ${code:-none}) — is the server up?"; exit 1; }

# --- 2. Served model ----------------------------------------------------------
echo "-- 2. served model --"
models_json=$(curl -s -m 10 "${AUTH[@]}" "$BASE_URL/v1/models")
echo "$models_json" | python3 -c "
import json,sys
d = json.load(sys.stdin)
ids = [m['id'] for m in d.get('data', [])]
sys.exit(0 if '${SERVED_NAME}' in ids else 1)
" && ok "/v1/models serves '${SERVED_NAME}'" || bad "served model id mismatch: $models_json"

# --- 3. Log evidence: DFlash2, NVFP4, context --------------------------------
echo "-- 3. startup-log evidence --"
LOG_FILE="$LOG_DIR/serve_512k.log"
[[ -f "$LOG_FILE" ]] || LOG_FILE="$LOG_DIR/serve.log"
grep_l() { grep -a -m1 "$1" "$LOG_FILE" 2>/dev/null; }
if [[ -f "$LOG_FILE" ]]; then
  if grep_l "max_model_len=524288" >/dev/null; then ok "max_model_len 524288 (512K) present in logs"; else bad "512K max_model_len not found in logs"; fi
  if grep_l "dflash" >/dev/null; then ok "DFlash 2 speculative config present in logs"; else bad "DFlash 2 not present in logs"; fi
  if grep_l "INKLING_SM120_NVFP4_KV\|NVFP4 KV\|nvfp4" >/dev/null; then ok "NVFP4 KV evidence in logs"; else bad "no NVFP4 evidence in logs"; fi
  if grep_l "INT8 lm_head\|INKLING_SM120_INT8_LM_HEAD" >/dev/null; then ok "INT8 lm_head evidence in logs"; else log "INT8 lm_head line not in logs (non-fatal)"; fi
  if grep_l "FP8.*attention\|INKLING_SM120_FP8_ATTN" >/dev/null; then ok "FP8 attention evidence in logs"; else log "FP8 attention line not in logs (non-fatal)"; fi
else
  log "no local serve log found (docker-mode: check 'docker logs ciru-inkling2-bw-vision-512k')"
fi

# --- 4. Chat completion (documented sampling: T=0.6, top_p=1.0, effort low) ---
echo "-- 4. chat completion --"
chat_code=$(curl -s -o /tmp/v_chat.json -m 120 -w "%{http_code}" "${AUTH[@]}" "$BASE_URL/v1/chat/completions" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "'"${SERVED_NAME}"'",
    "messages": [{"role": "user", "content": "Implement Tarjan strongly connected components in Python."}],
    "temperature": 0.6, "top_p": 1.0,
    "chat_template_kwargs": {"reasoning_effort": "low"}
  }')
content_len=$(python3 -c "
import json
try:
    d = json.load(open('/tmp/v_chat.json'))
    print(len(d['choices'][0]['message'].get('content') or ''))
except Exception: print(0)" 2>/dev/null || echo 0)
[[ "$chat_code" == "200" && "${content_len:-0}" -gt 20 ]] && ok "chat completion 200, ${content_len} chars" || bad "chat completion failed (HTTP $chat_code, content_len ${content_len:-0})"

# --- 5. Tool calling -----------------------------------------------------------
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

# --- 6. Vision (image:4 limit) -------------------------------------------------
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

# --- 7. Long-context prefill (>= 120K tokens proves KV cache at scale) ---------
echo "-- 7. long-context test (~120K tokens prefill) --"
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
code=$(curl -s -o /tmp/v_long.json -m 600 -w "%{http_code}" "${AUTH[@]}" "$BASE_URL/v1/chat/completions" \
  -H "Content-Type: application/json" --data @/tmp/v_longreq.json)
t1=$(date +%s)
python3 -c "
import json,sys
d = json.load(open('/tmp/v_long.json'))
u = d.get('usage', {})
sys.exit(0 if u.get('prompt_tokens', 0) > 100000 else 1)
" && ok "long-context prefill OK (prompt_tokens>100K, $((t1-t0))s wall)" || bad "long-context test failed (HTTP $code) — see /tmp/v_long.json"

echo "=============================================================="
echo " verify_server: $PASS passed, $FAIL failed"
echo "=============================================================="
[[ $FAIL -eq 0 ]] || exit 1
