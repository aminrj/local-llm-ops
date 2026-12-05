#!/usr/bin/env bash
set -euo pipefail

# The software factory's model server (`llm factory`): the agent profile (scripts/run-agent.sh: Qwen3.8-27B, 131k
# context, keys at q8_0, the vision projector on the GPU, 1024 image tokens, a thinking budget with a message) with
# what made the factory's steps slow taken out (measured 2026-11-30):
#   - One slot. With two, Lookout and Scout decoded beside a factory step and halved its speed (70 -> 33-40 tok/s),
#     and a third request queued. The factory runs one agent step at a time.
#   - The whole 131k context is that slot's. On the shared server the factory had to compact at ~67k (65% of a pool
#     two slots share); compaction took 39-47% of a step's time. Alone, it can use ~85% (the deepest step was ~91k).
#   - Its own port, alias and log, so the factory and `llm status` can tell it from the agent server.
# Same key as the agent server: the factory and the mTLS front end already hold it.
#
# Any llama-server not on the agent port counts as desk use for the arbiter: while this runs, the arbiter does not
# start the agent server, and the assistant, Lookout and Scout get 503 and retry. `llm agent` (or `llm off`) gives
# the GPU back.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Pinned to the model the factory was measured on, whatever `llm agent` has selected for the assistant.
# FACTORY_MODEL=qwen4 llm factory  tries the other one (the alias stays qwen3.8-27b-factory unless FACTORY_ALIAS is set).
export AGENT_MODEL="${FACTORY_MODEL:-qwen38}"
export AGENT_PORT="${FACTORY_PORT:-8084}"
export AGENT_PARALLEL=1
export AGENT_ALIAS="${FACTORY_ALIAS:-qwen3.8-27b-factory}"
export AGENT_EFFORT="${FACTORY_EFFORT:-low}"
export AGENT_REASONING_BUDGET="${FACTORY_REASONING_BUDGET:-4096}"  # a fallback: the factory sets a budget per request
export AGENT_LOG_FILE="${FACTORY_LOG_FILE:-$HOME/.local/share/llama-logs/factory.log}"
exec bash "$HERE/run-agent.sh"
