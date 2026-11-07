#!/usr/bin/env bash
set -uo pipefail

agent=${1-}
model=${2-}
thinking=${3-}
screenshot=${4-}
plugin_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
runtime=${XDG_RUNTIME_DIR:-/tmp}
prompt=
IFS= read -r -d '' prompt || true

selected=()
effort=()
[[ -z "$model" ]] || selected=(--model "$model")
[[ -z "$thinking" ]] || effort=(--effort "$thinking")
pi_thinking=$thinking
[[ "$pi_thinking" == none ]] && pi_thinking=off

case "$agent" in
  agy)
    args=("${selected[@]}" "${effort[@]}")
    [[ -z "$screenshot" ]] || args+=(--add-dir "$runtime")
    jq -cn --arg prompt "$prompt" '{type:"user",message:{role:"user",content:[{type:"text",text:$prompt}]}}' |
      "$plugin_dir/run-bounded.sh" 1048576 262144 600 \
        agy "${args[@]}" --input-format stream-json --output-format stream-json |
      jq -r 'select(.type == "result") | .result // empty'
    ;;
  claude)
    args=("${selected[@]}" "${effort[@]}")
    [[ -z "$screenshot" ]] || args+=(--add-dir "$runtime")
    printf '%s' "$prompt" | claude "${args[@]}" --print --output-format text --no-session-persistence
    ;;
  codex)
    args=(exec --ephemeral --color never --skip-git-repo-check "${selected[@]}")
    [[ -z "$thinking" ]] || args+=(-c "model_reasoning_effort=\"$thinking\"")
    [[ -z "$screenshot" ]] || args+=(--image "$screenshot")
    printf '%s' "$prompt" | codex "${args[@]}" -
    ;;
  copilot)
    args=(--silent --no-color "${selected[@]}" "${effort[@]}")
    [[ -z "$screenshot" ]] || args+=(--attachment "$screenshot")
    printf '%s' "$prompt" | copilot "${args[@]}"
    ;;
  crush)
    args=()
    printf '%s' "$prompt" | crush "${args[@]}" run "${selected[@]}"
    ;;
  grok)
    args=(--output-format plain "${selected[@]}")
    [[ -z "$thinking" ]] || args+=(--reasoning-effort "$thinking")
    printf '%s' "$prompt" | grok "${args[@]}" --single
    ;;
  hermes)
    args=("${selected[@]}")
    printf '%s' "$prompt" | hermes "${args[@]}" --oneshot
    ;;
  omp)
    args=(--print --no-session "${selected[@]}")
    [[ -z "$thinking" ]] || args+=(--thinking "$pi_thinking")
    [[ -z "$screenshot" ]] || args+=("@$screenshot")
    printf '%s' "$prompt" | omp "${args[@]}"
    ;;
  ollama)
    printf '%s' "$prompt" | "$plugin_dir/run-ollama.sh" "$model" "$screenshot"
    ;;
  opencode)
    printf '%s' "$prompt" | "$plugin_dir/run-opencode.sh" "$model" "$thinking" "$screenshot"
    ;;
  ori)
    args=(omp --print --no-session "${selected[@]}")
    [[ -z "$thinking" ]] || args+=(--reasoning-effort "$thinking")
    [[ -z "$screenshot" ]] || args+=("@$screenshot")
    printf '%s' "$prompt" | ori "${args[@]}"
    ;;
  pi)
    args=(--print --no-session "${selected[@]}")
    [[ -z "$thinking" ]] || args+=(--thinking "$pi_thinking")
    [[ -z "$screenshot" ]] || args+=("@$screenshot")
    printf '%s' "$prompt" | pi "${args[@]}"
    ;;
  *)
    printf 'Unknown agent: %s\n' "$agent" >&2
    exit 2
    ;;
esac
