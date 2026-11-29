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
# You don't run this by hand: the arbiter (scripts/arbiter.py) starts it when the
# GPU has been free long enough and stops it when you need the card. `llm 38`,
# `llm code`, `llm off` and `llm desk` stop it first, so your work always wins.
# The run script's guard refuses to start while any other llama-server runs.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF_DIR="${AGENT_CONF_DIR:-$HOME/.config/llm-agent}"

export PORT="${AGENT_PORT:-8090}"
export HOST="127.0.0.1"
export PARALLEL="${AGENT_PARALLEL:-2}"
export ALIAS="${AGENT_ALIAS:-qwen3.8-27b-agent}"
export EFFORT="${AGENT_EFFORT:-low}"
export API_KEY_FILE="${AGENT_API_KEY_FILE:-$CONF_DIR/api-key}"
export LOG_FILE="${AGENT_LOG_FILE:-$HOME/.local/share/llama-logs/agent.log}"
# The agent profile trades context it never uses for quality and speed (2026-11-29, measured on the software
# factory's runs: the deepest step reached ~91k tokens; half of all output was thinking; a screenshot took 11 s with
# the vision projector on the CPU and got ~430 image tokens, below the 1024 Qwen-VL asks for). At 131k the card has
# ~4.1 GB free (README "Context ceiling, measured"), which pays for:
#   - keys at q8_0: keys are the part of the cache most sensitive to quantization (exact identifiers in code)
#   - the vision projector on the GPU, and 1024 image tokens per screenshot
#   - a thinking budget with a message, so a cut-off ends cleanly instead of spilling into the answer
export CTX="${AGENT_CTX:-131072}"
export CACHE_K="${AGENT_CACHE_K:-q8_0}"
export CACHE_V="${AGENT_CACHE_V:-q4_0}"
export MMPROJ_OFFLOAD="${AGENT_MMPROJ_OFFLOAD:-1}"
export IMAGE_MIN_TOKENS="${AGENT_IMAGE_MIN_TOKENS:-1024}"
export REASONING_BUDGET="${AGENT_REASONING_BUDGET:-8192}"
export REASONING_BUDGET_MESSAGE="${AGENT_REASONING_BUDGET_MESSAGE:-Thinking budget reached. Decide and act now.}"

exec bash "$HERE/run-qwen3.8-27b.sh" "$EFFORT"
