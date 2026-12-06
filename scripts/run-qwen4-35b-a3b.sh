#!/usr/bin/env bash
set -euo pipefail

# Qwen4-35B-A3B (MoE, 3B active), on mainline llama.cpp.
#
# Flags follow the model card and Unsloth's guide rather than the Qwen3.8
# script, because the architecture differs in ways that change the right setup:
#
#   * The file is split in two. Part 1 is the transformer (19 GiB at IQ4_XS);
#     part 2 is the 10.7 GiB "engram" n-gram embedding table. The engram is
#     read row by row, so it belongs on SSD, not in VRAM:
#       --load-mode mmap --lazy-mode on -ot per_layer_token_embd=CPU
#     That needs mmap, so --no-mmap (used for the 3.8 dense model) is wrong here.
#   * MTP is embedded in every quant. --spec-type draft-mtp, depth 2 is the
#     vendor default (depth 3 only helps code, not prose).
#   * Sampling is the vendor's: thinking temp 1.0/top-p 0.95/top-k 20/min-p 0.
#   * Reasoning levels are xhigh|high (default)|low|off, not the 3.8 set.
#
# Own checkout ($HOME/llama.cpp-q4) and own log: nothing the 27B or the 35B-A3B
# daily driver run on is touched.
#
# Port 8083, the "A/B slot" shared with the Qwen3.6 MTP candidate. It has to be
# one of the desk ports (8081-8083): the arbiter treats anything answering
# there as the user's server and keeps the assistant off the GPU. 8084 is the
# factory profile, so it is not free. Only one model fits the card, so sharing
# the slot costs nothing.

LOG_DIR="$HOME/.local/share/llama-logs"
mkdir -p "$LOG_DIR"

MODEL_DIR="${MODEL_DIR:-$HOME/models/Qwen4-35B-A3B}"
QUANT="${QUANT:-UD-IQ4_XS}"
PORT="${PORT:-8083}"
CTX="${CTX:-131072}"
UBATCH="${UBATCH:-512}"
SPEC="${SPEC:-draft-mtp}"
SPEC_NMAX="${SPEC_NMAX:-2}"
EFFORT="${EFFORT:-default}"          # default | xhigh | high | low ; REASONING=off disables
REASONING="${REASONING:-on}"
CACHE_K="${CACHE_K:-q4_0}"
CACHE_V="${CACHE_V:-q4_0}"
CACHE_RAM="${CACHE_RAM:-4096}"
MOE_CACHE_MIB="${MOE_CACHE_MIB:-0}"  # only meaningful when experts are on CPU
LOG_FILE="${LOG_FILE:-$LOG_DIR/qwen4.log}"
SERVER="${SERVER:-$HOME/llama.cpp-q4/build/bin/llama-server}"
HOST="${HOST:-0.0.0.0}"
ALIAS="${ALIAS:-qwen4-35b-a3b}"
# The GGUF's own template with one change: minimal/medium/max map to low/high/xhigh instead of raising. Clients
# that speak OpenAI efforts (opencode's variants, Lookout's hunter_repair at "medium") got a 400 from the official
# one. CHAT_TEMPLATE= (empty) uses the template embedded in the GGUF.
CHAT_TEMPLATE="${CHAT_TEMPLATE-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/templates/qwen4-35b-a3b.jinja}"
# Knobs the assistant profile (scripts/run-agent.sh) sets; the defaults are the
# desk profile: one slot, no key, no vision projector, no thinking budget.
PARALLEL="${PARALLEL:-1}"
API_KEY_FILE="${API_KEY_FILE:-}"
MMPROJ_FILE="${MMPROJ_FILE:-}"            # path to mmproj-F16.gguf; empty = text only
MMPROJ_OFFLOAD="${MMPROJ_OFFLOAD:-0}"     # 1 = projector on the GPU (costs ~1 GiB)
IMAGE_MIN_TOKENS="${IMAGE_MIN_TOKENS:-}"
REASONING_BUDGET="${REASONING_BUDGET:-}"
REASONING_BUDGET_MESSAGE="${REASONING_BUDGET_MESSAGE:-}"

# Positional argument wins over the environment: `llm q4 low`, `llm q4 off`.
# Qwen4's levels are xhigh | high (template default) | low | off - not the
# minimal/medium/max set the 3.8 template takes.
if [ $# -gt 0 ]; then
  case "$1" in
    off)                 REASONING=off; shift ;;
    default|low|high|xhigh) EFFORT="$1"; shift ;;
    *) echo "ERROR: unknown reasoning effort '$1'. Expected: default low high xhigh off" >&2; exit 1 ;;
  esac
fi

MODEL_FILE="$MODEL_DIR/$QUANT/Qwen4-35B-A3B-$QUANT-00001-of-00002.gguf"

[ -x "$SERVER" ] || { echo "ERROR: $SERVER not built: LLAMA_DIR=\$HOME/llama.cpp-q4 bash scripts/build-llamacpp.sh" >&2; exit 1; }
[ -f "$MODEL_FILE" ] || { echo "ERROR: $MODEL_FILE not found." >&2; exit 1; }
[ -z "$CHAT_TEMPLATE" ] || [ -f "$CHAT_TEMPLATE" ] || { echo "ERROR: CHAT_TEMPLATE $CHAT_TEMPLATE not found." >&2; exit 1; }

# 24 GB holds one model. Never start on top of a live server.
if pgrep -x llama-server >/dev/null 2>&1; then
  echo "ERROR: another llama-server is running — refusing to start." >&2
  exit 1
fi

if [ "$REASONING" = "off" ]; then
  SAMPLING=(--reasoning off --temp 0.7 --top-p 0.8 --top-k 20 --min-p 0.0 --presence-penalty 1.5)
else
  SAMPLING=(--temp 1.0 --top-p 0.95 --top-k 20 --min-p 0.0 --reasoning-effort "$EFFORT")
fi

AUTH_ARGS=()
if [ -n "$API_KEY_FILE" ]; then
  [ -r "$API_KEY_FILE" ] || { echo "ERROR: API_KEY_FILE $API_KEY_FILE is not readable." >&2; exit 1; }
  AUTH_ARGS=(--api-key-file "$API_KEY_FILE")
fi

EXTRA_ARGS=()
[ -n "$CHAT_TEMPLATE" ] && EXTRA_ARGS+=(--chat-template-file "$CHAT_TEMPLATE")
if [ -n "$MMPROJ_FILE" ]; then
  [ -f "$MMPROJ_FILE" ] || { echo "ERROR: $MMPROJ_FILE not found. Run: make download-qwen4" >&2; exit 1; }
  EXTRA_ARGS+=(--mmproj "$MMPROJ_FILE")
  [ "$MMPROJ_OFFLOAD" = "1" ] || EXTRA_ARGS+=(--no-mmproj-offload)
fi
[ -n "$IMAGE_MIN_TOKENS" ] && EXTRA_ARGS+=(--image-min-tokens "$IMAGE_MIN_TOKENS")
[ -n "$REASONING_BUDGET" ] && EXTRA_ARGS+=(--reasoning-budget "$REASONING_BUDGET")
[ -n "$REASONING_BUDGET_MESSAGE" ] && EXTRA_ARGS+=(--reasoning-budget-message "$REASONING_BUDGET_MESSAGE")

SPEC_ARGS=()
[[ "$SPEC" != "none" ]] && SPEC_ARGS=(--spec-type "$SPEC" --spec-draft-n-max "$SPEC_NMAX")

echo "model=$(basename "$MODEL_FILE") parallel=$PARALLEL ctx=$CTX ub=$UBATCH spec=$SPEC/$SPEC_NMAX kv=$CACHE_K/$CACHE_V reasoning=$REASONING/$EFFORT port=$PORT"

bash "$(dirname "${BASH_SOURCE[0]}")/_launch-server.sh" "$PORT" "$LOG_FILE" -- "$SERVER" \
  --model "$MODEL_FILE" \
  --alias "$ALIAS" \
  --port "$PORT" --host "$HOST" \
  ${AUTH_ARGS[@]+"${AUTH_ARGS[@]}"} \
  --ctx-size "$CTX" \
  --n-gpu-layers 99 \
  --load-mode mmap --lazy-mode on -ot per_layer_token_embd=CPU \
  --moe-cache-mib "$MOE_CACHE_MIB" \
  ${SPEC_ARGS[@]+"${SPEC_ARGS[@]}"} \
  "${SAMPLING[@]}" \
  --cache-type-k "$CACHE_K" --cache-type-v "$CACHE_V" \
  --cache-ram "$CACHE_RAM" \
  --kv-unified --flash-attn on \
  -b 2048 -ub "$UBATCH" \
  --jinja --no-context-shift \
  --reasoning-preserve \
  --parallel "$PARALLEL" \
  ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"} \
  -to 3600

exec bash "$(dirname "${BASH_SOURCE[0]}")/_wait-ready.sh" "$PORT" "$LOG_FILE"
