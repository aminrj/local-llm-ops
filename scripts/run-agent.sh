#!/usr/bin/env bash
set -euo pipefail

# The personal assistant's model server: the same Qwen3.8-27B build and quant as
# `llm 38`, with a profile of its own.
#
#   - 127.0.0.1 only. The assistant VMs reach it through Caddy on :8743 with
#     mutual TLS (agent/Caddyfile), never directly.
#   - Two slots: the Inside and Outside agents can run at the same time. They
#     share the one unified KV cache, so one long job leaves less for the other.
#   - Its own alias and log, so `llm status` and the logs tell the two apart.
#   - An API key, so even a process on this machine can't use it by accident.
#   - Reasoning effort low by default; jobs ask for more per request.
#
# Which model: Qwen3.8-27B (default) or Qwen4-35B-A3B. The choice is read at every start, from $AGENT_MODEL or the
# file $AGENT_CONF_DIR/model (qwen38 | qwen4), so it needs no arbiter restart and applies the next time the arbiter
# loads the server. `llm agent q4` / `llm agent 38` write that file and load the model now. Both listen on
# :8090 with the same key and log, so the TLS front end, the arbiter and the clients see no difference.
#
# You don't run this by hand: the arbiter (scripts/arbiter.py) starts it when the
# GPU has been free long enough and stops it when you need the card. `llm 38`,
# `llm code`, `llm off` and `llm desk` stop it first, so your work always wins.
# The run script's guard refuses to start while any other llama-server runs.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF_DIR="${AGENT_CONF_DIR:-$HOME/.config/llm-agent}"

MODEL="${AGENT_MODEL:-}"
[ -z "$MODEL" ] && [ -r "$CONF_DIR/model" ] && MODEL="$(tr -d '[:space:]' < "$CONF_DIR/model")"
case "${MODEL:-qwen38}" in
  qwen38|38|3.8) MODEL=qwen38 ;;
  qwen4|q4|4)    MODEL=qwen4 ;;
  *) echo "ERROR: unknown assistant model '$MODEL' (expected qwen38 or qwen4)." >&2; exit 1 ;;
esac

export PORT="${AGENT_PORT:-8090}"
export HOST="127.0.0.1"
export PARALLEL="${AGENT_PARALLEL:-2}"
export EFFORT="${AGENT_EFFORT:-low}"
export API_KEY_FILE="${AGENT_API_KEY_FILE:-$CONF_DIR/api-key}"
# The arbiter reads agent.log's mtime to see assistant requests, so both models write to it.
export LOG_FILE="${AGENT_LOG_FILE:-$HOME/.local/share/llama-logs/agent.log}"
export CTX="${AGENT_CTX:-131072}"
export MMPROJ_OFFLOAD="${AGENT_MMPROJ_OFFLOAD:-1}"
export IMAGE_MIN_TOKENS="${AGENT_IMAGE_MIN_TOKENS:-1024}"
export REASONING_BUDGET="${AGENT_REASONING_BUDGET:-8192}"
export REASONING_BUDGET_MESSAGE="${AGENT_REASONING_BUDGET_MESSAGE:-Thinking budget reached. Decide and act now.}"

if [ "$MODEL" = qwen4 ]; then
  # Qwen4-35B-A3B: ten of its 40 layers keep a KV cache, so the cache is small and the weights are what fill the card.
  # Settings are the ones measured for this profile (README "Qwen4 as the assistant's model").
  export ALIAS="${AGENT_ALIAS:-qwen4-35b-a3b-agent}"
  export CACHE_K="${AGENT_CACHE_K:-q4_0}"
  export CACHE_V="${AGENT_CACHE_V:-q4_0}"
  export UBATCH="${AGENT_UBATCH:-512}"
  # MTP is off: with the projector on the GPU it leaves 542 MiB free at idle, under the 700 this box needs. The projector
  # wins the trade: a fresh screenshot takes 1.2 s on the GPU and 9.6 s on the CPU, MTP buys ~1.3x on code decode.
  # AGENT_SPEC=draft-mtp AGENT_MMPROJ_OFFLOAD=0 flips it (1.2 GiB free, fast decode, slow screenshots).
  export SPEC="${AGENT_SPEC:-none}"
  export MMPROJ_FILE="${AGENT_MMPROJ_FILE:-$HOME/models/Qwen4-35B-A3B/mmproj-F16.gguf}"
  exec bash "$HERE/run-qwen4-35b-a3b.sh" "$EFFORT"
fi

# The agent profile trades context it never uses for quality and speed (2026-11-29, measured on the software
# factory's runs: the deepest step reached ~91k tokens; half of all output was thinking; a screenshot took 11 s with
# the vision projector on the CPU and got ~430 image tokens, below the 1024 Qwen-VL asks for). At 131k the card has
# ~4.1 GB free (README "Context ceiling, measured"), which pays for:
#   - keys at q8_0: keys are the part of the cache most sensitive to quantization (exact identifiers in code)
#   - the vision projector on the GPU, and 1024 image tokens per screenshot
#   - a thinking budget with a message, so a cut-off ends cleanly instead of spilling into the answer
export ALIAS="${AGENT_ALIAS:-qwen3.8-27b-agent}"
export CACHE_K="${AGENT_CACHE_K:-q8_0}"
export CACHE_V="${AGENT_CACHE_V:-q4_0}"

exec bash "$HERE/run-qwen3.8-27b.sh" "$EFFORT"
