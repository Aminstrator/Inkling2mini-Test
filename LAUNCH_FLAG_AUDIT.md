# Launch Command Audit — `launch_512k.sh` vs CIRU `vision-512k` @ `dff576e`

**Method:** `sandbox-tools/flag_audit.py` executes both launch paths in dry-run mode —
CIRU's own `scripts/serve.sh --preset vision-512k --dry-run` (docker-mode) and our
`launch_512k.sh --dry-run` (pod-image mode) — tokenizes both argument vectors and the
engine environment blocks, normalizes run-specific values (model/drafter paths, port),
and diffs them. Nothing is eyeballed; the table below is generated output.

**Engine verdict:** every vLLM flag, every constant, and every `INKLING_SM120_*` /
`TORCH_CUDA_ARCH_LIST` environment variable is **identical** to CIRU's documented
`vision-512k` preset. The only additions are `--api-key` (auth for a public bind) and
the direct `0.0.0.0:18753` bind replacing the docker `18753→8000` port map. The 1M
preset (`context-1m`) is not used anywhere.

| Setting (vLLM arg) | CIRU `vision-512k` @ dff576e | Our `launch_512k.sh` | Identical? |
|---|---|---|---|
| <MODEL_DIR> | `<MODEL_DIR>` | `<MODEL_DIR>` | YES |
| --host | `0.0.0.0` | `0.0.0.0` | YES |
| --port | `<PORT>` | `<PORT>` | YES |
| --served-model-name | `main` | `main` | YES |
| --tensor-parallel-size | `1` | `1` | YES |
| --gpu-memory-utilization | `0.84` | `0.84` | YES |
| --max-model-len | `524288` | `524288` | YES |
| --max-num-batched-tokens | `2048` | `2048` | YES |
| --max-num-seqs | `16` | `16` | YES |
| --kv-cache-memory-bytes | `8100000000` | `8100000000` | YES |
| --kv-cache-dtype | `fp8` | `fp8` | YES |
| --limit-mm-per-prompt | `{"image":4}` | `{"image":4}` | YES |
| --enable-prefix-caching | (flag only) | (flag only) | YES |
| --async-scheduling | (flag only) | (flag only) | YES |
| --reasoning-parser | `inkling` | `inkling` | YES |
| --enable-auto-tool-choice | (flag only) | (flag only) | YES |
| --tool-call-parser | `inkling` | `inkling` | YES |
| --kernel-config | `{"ir_op_priority":{"rms_norm":["native"],"fused_add_rms_norm":["native"],"rotary_embedding":["native"],"rotary_embedding_query_only":["native"]}}` | `{"ir_op_priority":{"rms_norm":["native"],"fused_add_rms_norm":["native"],"rotary_embedding":["native"],"rotary_embedding_query_only":["native"]}}` | YES |
| --compilation-config | `{"cudagraph_capture_sizes":[1,2,4,8,16,32,64,128]}` | `{"cudagraph_capture_sizes":[1,2,4,8,16,32,64,128]}` | YES |
| --speculative-config | `{"method":"dflash","model":"<DFLASH2_DIR>","num_speculative_tokens":7,"draft_sample_method":"probabilistic","attention_backend":"FLASH_ATTN","kv_cache_dtype":"bfloat16"}` | `{"method":"dflash","model":"<DFLASH2_DIR>","num_speculative_tokens":7,"draft_sample_method":"probabilistic","attention_backend":"FLASH_ATTN","kv_cache_dtype":"bfloat16"}` | YES |
| --api-key | `— (absent)` | `TESTKEY` | NO |

| Engine environment variable | CIRU serve.sh (docker -e) | Our launch_512k.sh | Identical? |
|---|---|---|---|
| HF_HUB_OFFLINE | 1 | 1 | YES |
| INKLING_SM120_DFLASH2_INT8 | 1 | 1 | YES |
| INKLING_SM120_FP8_ATTN | 1 | 1 | YES |
| INKLING_SM120_INT8_LM_HEAD | 1 | 1 | YES |
| INKLING_SM120_NVFP4_KV | 1 | 1 | YES |
| TORCH_CUDA_ARCH_LIST | 12.0 | 12.0 | YES |
| VLLM_NO_USAGE_STATS | 1 | 1 | YES |

VERDICT: DIFFERENCES FOUND — see rows marked NO above

Documented intentional differences (not vLLM flags):
- Host/port: CIRU serves 0.0.0.0:8000 inside docker and maps host 18753→8000 (`-p 18753:8000`);
  pod-image mode has no docker mapping, so the same vLLM flags bind 0.0.0.0:18753 directly.
- Model/drafter paths: /models/target and /models/dflash2 (docker bind-mounts) become the
  cloud-drive paths $TARGET_MODEL_DIR and $DFLASH2_DIR on EcoHash.
- --api-key: added (vLLM native flag) because the API binds a public interface; see DEPLOYMENT_NOTES §6.
