#!/usr/bin/env bash
set -uo pipefail

# One-command model switching. 24 GB fits exactly one model, so switching
# always means stop-then-start; this just does both and refuses to leave you
# with nothing running by accident.
#
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  cat <<'USAGE'
One-command model switching. 24 GB fits exactly one model, so switching always
means stop-then-start; this does both and refuses to leave you with nothing
running by accident.

  llm 38 [effort]   Qwen3.8-27B dense   :8082   llamacpp-27b/qwen3.8-27b
  llm q4 [effort]  Qwen4-35B-A3B MoE   :8083   (also: llm q435b, llm 4)
  llm code          Qwen3.6-35B-A3B MoE :8081   llamacpp/qwen3.6-35b-a3b
  llm mtp           Qwen3.6-35B-A3B MTP :8083   llamacpp-mtp/qwen3.6-35b-a3b-mtp
  llm bee           Qwen3.6-27B DFlash  :8082   beellama/qwen3.6-27b-dflash
  llm factory       Qwen3.8-27B, the software factory's profile :8084 (one slot, 131k, key)
  llm off           stop everything (the assistant may take the GPU after 10 min)
  llm desk [hours]  keep the GPU for yourself (default 4 h): stops the assistant's model and
                    loads your desk model (Qwen4 unless set below), unless a desk model already serves
  llm desk model [q4|38|code]  show or set the model `llm desk` loads (no GPU change)
  llm agent         stop any desk model, lift the hold, and load the assistant's model now
  llm agent q4|38   pick the assistant's model (Qwen4-35B-A3B | Qwen3.8-27B) and load it now,
                    replacing whatever is serving, even the other assistant model
  llm agent model [q4|38]  show the assistant's model; with an argument, select it without
                    touching the GPU (it loads that model the next time the arbiter starts it)
  llm stayon [hours] keep the PC on (default 4 h; 0 lifts it): no auto-off. Needed when
                    nobody is signed in to Windows and no SSH session is open, e.g. a
                    detached tmux running a long job
  llm status        what is running, on which port, free VRAM, and the arbiter's state

Qwen4 takes xhigh | high | low | off (default = the template's high):
  llm q4 low              llm q4 off      (off = non-thinking sampling profile)

Reasoning effort applies to `llm 38` and `llm q4` only: they are the builds with
--reasoning-effort. `llm 38` defaults to medium; the template's own default is
xhigh, which roughly doubles generated tokens per turn.

  llm 38 low              minimal | low | medium | high | xhigh | max | default
  EFFORT=xhigh llm 38     same thing via the environment

USAGE
  exit "${1:-0}"
}

status() {
  local found=0
  # -m is not optional here: on this box a connection to a closed port hangs
  # until it times out rather than being refused, so an un-timed probe stalls
  # for as long as curl will wait.
  for port in 8081 8082 8083 8084 8090; do
    if curl -sf -m 2 "http://127.0.0.1:$port/health" >/dev/null 2>&1; then
      local alias_name
      alias_name=$(curl -sf -m 2 "http://127.0.0.1:$port/v1/models" 2>/dev/null \
        | python3 -c 'import json,sys; print(json.load(sys.stdin)["models"][0]["name"])' 2>/dev/null)
      echo "  :$port  ${alias_name:-unknown}"
      found=1
    fi
  done
  (( found )) || echo "  nothing serving"
  local arb
  arb=$(curl -sf -m 2 "http://127.0.0.1:8091/status" 2>/dev/null \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["state"] + ": " + d["reason"] + ("\n  power: " + d["power"] if d.get("power") else ""))' 2>/dev/null)
  echo "  arbiter: ${arb:-not running (make agent-setup)}"
  local sel run
  sel=$(agent_selected); run=$(agent_running)
  echo "  assistant model: $(agent_model_name "$sel") selected${run:+, $(agent_model_name "$run") serving}$([ -n "$run" ] && [ "$run" != "$sel" ] && echo ' (differs; the selection applies at the next load)')"
  if command -v nvidia-smi &>/dev/null; then
    read -r used total < <(nvidia-smi --query-gpu=memory.used,memory.total \
      --format=csv,noheader,nounits -i 0 | tr -d ',')
    echo "  VRAM: ${used} / ${total} MiB used ($((total - used)) MiB free)"
  fi
}

# The assistant's model: $AGENT_MODEL, else the file scripts/run-agent.sh reads at every start.
AGENT_CONF="${AGENT_CONF_DIR:-$HOME/.config/llm-agent}"

norm_model() {
  case "$1" in
    38|qwen38|3.8|qwen3.8) echo qwen38 ;;
    q4|q435b|qwen4|4)      echo qwen4 ;;
    *) return 1 ;;
  esac
}

agent_selected() {
  local m="${AGENT_MODEL:-}"
  [ -z "$m" ] && [ -r "$AGENT_CONF/model" ] && m="$(tr -d '[:space:]' < "$AGENT_CONF/model")"
  norm_model "${m:-qwen38}" || echo "invalid:$m"
}

# Which model the assistant's server is running right now, read from its command line (no API key needed).
agent_running() {
  local line
  line=$(pgrep -a -x llama-server 2>/dev/null | grep -- '--port 8090' | head -1) || true
  case "$line" in
    "")         echo "" ;;
    *Qwen4*)    echo qwen4 ;;
    *Qwen3.8*)  echo qwen38 ;;
    *)          echo unknown ;;
  esac
}

# The model `llm desk` loads: $DESK_MODEL, else $AGENT_CONF/desk-model (q4 | 38 | code), else q4.
desk_selected() {
  local m="${DESK_MODEL:-}"
  [ -z "$m" ] && [ -r "$AGENT_CONF/desk-model" ] && m="$(tr -d '[:space:]' < "$AGENT_CONF/desk-model")"
  echo "${m:-q4}"
}

agent_model_name() {
  case "$1" in
    qwen4)  echo "Qwen4-35B-A3B" ;;
    qwen38) echo "Qwen3.8-27B" ;;
    "")     echo "nothing" ;;
    invalid:*) echo "INVALID selection '${1#invalid:}' (run-agent.sh will refuse to start)" ;;
    *)      echo "an unrecognised model" ;;
  esac
}

# Validate the effort here, before codeoff runs. The run script checks it too,
# but by then the previous server is already dead — a typo should not cost you
# a live session and a 150k-token re-prefill.
check_effort() {
  [ $# -eq 0 ] && return 0
  case "$1" in
    minimal|low|medium|high|xhigh|max|default) ;;
    *) echo "ERROR: unknown reasoning effort '$1'." >&2
       echo "       Expected one of: minimal low medium high xhigh max default" >&2
       exit 1 ;;
  esac
  if [ $# -gt 1 ]; then
    shift
    echo "ERROR: unexpected extra arguments: $*" >&2
    exit 1
  fi
}

check_effort_q4() {
  [ $# -eq 0 ] && return 0
  case "$1" in
    default|low|high|xhigh|off) ;;
    *) echo "ERROR: unknown Qwen4 reasoning effort '$1'." >&2
       echo "       Expected one of: default low high xhigh off" >&2
       exit 1 ;;
  esac
  if [ $# -gt 1 ]; then shift; echo "ERROR: unexpected extra arguments: $*" >&2; exit 1; fi
}

# Only `llm 38` and `llm q4` take an argument. The others run on a build with no
# --reasoning-effort flag, so silently swallowing one would be a lie.
no_args() {
  local t="$1"; shift
  if [ $# -gt 0 ]; then
    echo "ERROR: 'llm $t' takes no arguments (got: $*)." >&2
    echo "       Reasoning effort is supported on 'llm 38' and 'llm q4' only." >&2
    exit 1
  fi
}

target="${1:-status}"

case "$target" in
  status|st)      echo "Serving:"; status ;;
  off|stop)       exec bash "$HERE/codeoff.sh" ;;
  desk)           shift
                  if [ "${1:-}" = model ]; then
                    shift
                    if [ $# -eq 0 ]; then echo "desk model: $(desk_selected)"; exit 0; fi
                    case "$1" in q4|38|code) ;; *) echo "ERROR: unknown desk model '$1'. Expected: q4 | 38 | code" >&2; exit 1 ;; esac
                    mkdir -p "$AGENT_CONF"; echo "$1" > "$AGENT_CONF/desk-model"
                    echo "llm desk now loads '$1'. Nothing was started or stopped."; exit 0
                  fi
                  hours="${1:-4}"
                  [[ "$hours" =~ ^[0-9]+([.][0-9]+)?$ ]] || { echo "ERROR: 'llm desk' takes hours, e.g. llm desk 4" >&2; exit 1; }
                  curl -sf -m 30 -X POST -H 'Content-Type: application/json' -d "{\"hours\": $hours}" \
                    http://127.0.0.1:8091/hold >/dev/null || { echo "ERROR: arbiter not running (make agent-setup)" >&2; exit 1; }
                  echo "GPU held for you for ${hours} h; the assistant's model is stopped."
                  # A desk model already serving (or loading) is left alone: no lost KV, no reload.
                  if pgrep -a -x llama-server 2>/dev/null | grep -qv -- '--port 8090'; then status; exit 0; fi
                  m=$(desk_selected)
                  echo "Loading your desk model: llm $m"
                  bash "$HERE/codeoff.sh" >/dev/null 2>&1   # the assistant's server, if the arbiter is still stopping it
                  exec bash "$HERE/llm.sh" "$m" ;;
  stayon)         shift; hours="${1:-4}"
                  [[ "$hours" =~ ^[0-9]+([.][0-9]+)?$ ]] || { echo "ERROR: 'llm stayon' takes hours, e.g. llm stayon 4" >&2; exit 1; }
                  curl -sf -m 30 -X POST -H 'Content-Type: application/json' -d "{\"hours\": $hours}" \
                    http://127.0.0.1:8091/stayon >/dev/null || { echo "ERROR: arbiter not running (make agent-setup)" >&2; exit 1; }
                  if [ "$hours" = 0 ]; then echo "stayon lifted; the PC may switch itself off when idle."
                  else echo "The PC stays on for ${hours} h (no auto-off)."; fi; status ;;
  agent)          shift
                  if [ "${1:-}" = model ]; then
                    shift
                    if [ $# -eq 0 ]; then
                      echo "assistant model: $(agent_model_name "$(agent_selected)") selected; serving: $(agent_model_name "$(agent_running)")"
                      exit 0
                    fi
                    m=$(norm_model "$1") || { echo "ERROR: unknown assistant model '$1'. Expected: 38 | q4" >&2; exit 1; }
                    shift; [ $# -eq 0 ] || { echo "ERROR: unexpected extra arguments: $*" >&2; exit 1; }
                    mkdir -p "$AGENT_CONF"; echo "$m" > "$AGENT_CONF/model"
                    echo "Assistant model set to $(agent_model_name "$m"). It loads that model the next time the arbiter starts it;"
                    echo "nothing was stopped. 'llm agent $([ "$m" = qwen4 ] && echo q4 || echo 38)' switches right now."; exit 0
                  fi
                  if [ $# -gt 0 ]; then
                    m=$(norm_model "$1") || { echo "ERROR: unknown assistant model '$1'. Expected: 38 | q4 (or no argument)" >&2; exit 1; }
                    shift; [ $# -eq 0 ] || { echo "ERROR: unexpected extra arguments: $*" >&2; exit 1; }
                    mkdir -p "$AGENT_CONF"; echo "$m" > "$AGENT_CONF/model"
                    run=$(agent_running)
                    if [ "$run" = "$m" ] && ! pgrep -a -x llama-server 2>/dev/null | grep -qv -- '--port 8090'; then
                      curl -sf -m 30 -X POST http://127.0.0.1:8091/release >/dev/null \
                        || { echo "ERROR: arbiter not running (make agent-setup)" >&2; exit 1; }
                      echo "Already serving $(agent_model_name "$m") for the assistant; hold lifted."; status; exit 0
                    fi
                    # Free the card first (this stops the other assistant model too), then lift the hold. Releasing is an
                    # explicit "start now" to the arbiter: with the GPU free it launches run-agent.sh itself inside that
                    # call, and reads the model file written above. So wait for its server instead of racing it (a second
                    # launch fails on the llm-8090 unit name). Launch here only if no server appears, e.g. the arbiter
                    # judged the card busy.
                    bash "$HERE/codeoff.sh" >/dev/null 2>&1
                    curl -sf -m 30 -X POST http://127.0.0.1:8091/release >/dev/null \
                      || { echo "ERROR: arbiter not running (make agent-setup)" >&2; exit 1; }
                    for _ in $(seq 1 25); do
                      pgrep -f 'llama-server.*--port 8090' >/dev/null 2>&1 && break
                      sleep 1
                    done
                    if pgrep -f 'llama-server.*--port 8090' >/dev/null 2>&1; then
                      bash "$HERE/_wait-ready.sh" 8090 "${AGENT_LOG_FILE:-$HOME/.local/share/llama-logs/agent.log}" || exit 1
                    else
                      bash "$HERE/run-agent.sh" || exit 1
                    fi
                    echo "The assistant is serving $(agent_model_name "$m")."; status; exit 0
                  fi
                  if pgrep -a -x llama-server 2>/dev/null | grep -qv -- '--port 8090'; then
                    bash "$HERE/codeoff.sh"
                  fi
                  curl -sf -m 30 -X POST http://127.0.0.1:8091/release >/dev/null \
                    || { echo "ERROR: arbiter not running (make agent-setup)" >&2; exit 1; }
                  echo "Hold lifted; the assistant is loading (or already serving) its model."; status ;;
  38|qwen38|3.8)  shift; check_effort "$@"
                  bash "$HERE/codeoff.sh" >/dev/null 2>&1
                  exec bash "$HERE/run-qwen3.8-27b.sh" "$@" ;;
  q4|q435b|q4-35b|qwen4|4)
                  shift; check_effort_q4 "$@"
                  bash "$HERE/codeoff.sh" >/dev/null 2>&1
                  exec bash "$HERE/run-qwen4-35b-a3b.sh" "$@" ;;
  code|codemode)  shift; no_args "code" "$@"
                  bash "$HERE/codeoff.sh" >/dev/null 2>&1
                  exec bash "$HERE/run-qwen3.6-35b-a3b.sh" ;;
  bee|beellama)   shift; no_args "bee" "$@"
                  bash "$HERE/codeoff.sh" >/dev/null 2>&1
                  exec bash "$HERE/run-beellama-qwen3.6-27b.sh" ;;
  factory)        shift; no_args "factory" "$@"
                  bash "$HERE/codeoff.sh" >/dev/null 2>&1
                  exec bash "$HERE/run-factory.sh" ;;
  mtp)            shift; no_args "mtp" "$@"
                  bash "$HERE/codeoff.sh" >/dev/null 2>&1
                  exec bash "$HERE/run-qwen3.6-35b-a3b-mtp.sh" ;;
  -h|--help|help) usage 0 ;;
  *)              echo "Unknown target: $target" >&2; usage 1 ;;
esac
