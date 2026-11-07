#!/usr/bin/env bash
set -uo pipefail
export LC_ALL=C

prompt=$(cat)
model=${1-}
screenshot=${3-}
runtime=${XDG_RUNTIME_DIR:-/tmp}
state="$runtime/orbit-opencode-server-v2"
legacy_state="$runtime/orbit-opencode-server"
data="$state/data"
workspace="$state/workspace"
base_url="http://127.0.0.1:4097"
directory=$workspace
plugin_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
opencode=$(command -v opencode || true)
if [[ -z "$opencode" && -x "$HOME/.local/share/mise/installs/opencode/latest/opencode" ]]; then
  opencode="$HOME/.local/share/mise/installs/opencode/latest/opencode"
fi
session=""
request_pid=""
permission_pid=""
event_ready="$state/events-$$.ready"
attached_screenshot=""
response="$state/response-$$.json"
session_response="$state/session-$$.json"
event_pipe="$state/events-$$.pipe"
readonly api_max_bytes=1048576
readonly event_max_bytes=4194304
readonly event_line_max_bytes=65536
readonly request_deadline=600
readonly kill_grace_attempts=30

if [[ -z "$opencode" ]]; then
  printf 'Orbit could not find the opencode executable.\n' >&2
  exit 127
fi

umask 077
mkdir -p "$data/opencode" "$workspace"
ln -sfn "$HOME/.local/share/opencode/auth.json" "$data/opencode/auth.json"

if [[ -n "$screenshot" ]]; then
  attached_screenshot="$workspace/screenshot-$$.png"
  cp -- "$screenshot" "$attached_screenshot"
fi

server_ready() {
  curl --silent --fail --connect-timeout 1 --max-time 1 --max-filesize "$api_max_bytes" \
    "$base_url/global/health" >/dev/null
}

managed_server_pid() {
  local pid_file=$1
  local pid cmdline
  [[ -s "$pid_file" ]] || return 1
  pid=$(<"$pid_file")
  [[ "$pid" =~ ^[0-9]+$ && -r "/proc/$pid/cmdline" ]] || return 1
  cmdline=$(tr '\0' ' ' <"/proc/$pid/cmdline")
  [[ "$cmdline" == *opencode*serve*--port\ 4097* ]] || return 1
  printf '%s' "$pid"
}

bounded_server_pid() {
  local pid=$1 cmdline
  [[ -r "/proc/$pid/cmdline" ]] || return 1
  cmdline=$(tr '\0' ' ' <"/proc/$pid/cmdline")
  [[ "$cmdline" == *run-bounded.sh*opencode*serve*--port\ 4097* ]]
}

start_server() {
  (
    flock 9

    if legacy_pid=$(managed_server_pid "$legacy_state/server.pid"); then
      terminate_pid "$legacy_pid"
    fi

    if server_ready; then
      if current_pid=$(managed_server_pid "$state/server.pid"); then
        bounded_server_pid "$current_pid" && exit 0
        terminate_pid "$current_pid"
        for ((attempt = 0; attempt < kill_grace_attempts; attempt++)); do
          server_ready || break
          sleep 0.1
        done
      fi
      if server_ready; then
        printf 'Port 4097 is already used by a server Orbit did not start.\n' >&2
        exit 1
      fi
    fi

    if old_pid=$(managed_server_pid "$state/server.pid"); then
      terminate_pid "$old_pid"
    fi

    : >"$state/server.log"
    nohup "$plugin_dir/run-bounded.sh" 1048576 1048576 86400 env \
      XDG_DATA_HOME="$data" \
      OPENCODE_CONFIG_CONTENT='{"permission":{"*":"deny","read":"ask","glob":"ask","grep":"ask","list":"ask","edit":"ask","bash":"ask","external_directory":"deny"}}' \
      "$opencode" serve --hostname 127.0.0.1 --port 4097 \
      </dev/null >>"$state/server.log" 2>&1 9>&- &
    echo "$!" >"$state/server.pid"

    for ((attempt = 0; attempt < 150; attempt++)); do
      server_ready && exit 0
      sleep 0.1
    done
    exit 1
  ) 9>"$state/server.lock"
}

session_url() {
  local suffix=${1-}
  local encoded
  encoded=$(jq -rn --arg value "$directory" '$value | @uri')
  printf '%s/session/%s%s?directory=%s' "$base_url" "$session" "$suffix" "$encoded"
}

discard_session() {
  [[ -n "$session" ]] || return
  curl --silent --connect-timeout 1 --max-time 2 --max-filesize "$api_max_bytes" \
    -X DELETE "$(session_url)" >/dev/null 2>&1 || true
  session=""
}

terminate_pid() {
  local pid=${1-}
  [[ "$pid" =~ ^[0-9]+$ ]] || return
  kill -TERM "$pid" 2>/dev/null || return
  for ((attempt = 0; attempt < kill_grace_attempts; attempt++)); do
    kill -0 "$pid" 2>/dev/null || return
    sleep 0.1
  done
  kill -KILL "$pid" 2>/dev/null || true
  for ((attempt = 0; attempt < kill_grace_attempts; attempt++)); do
    kill -0 "$pid" 2>/dev/null || return
    sleep 0.1
  done
}

cleanup() {
  terminate_pid "$request_pid"
  terminate_pid "$permission_pid"
  discard_session
  rm -f -- "$event_ready" "$event_pipe" "$response" "$session_response"
  [[ -z "$attached_screenshot" ]] || rm -f -- "$attached_screenshot"
}

handle_permissions() {
  local line event permission_id title pattern action response event_status event_curl_pid=""
  trap 'terminate_pid "$event_curl_pid"; exit 130' INT TERM HUP
  rm -f -- "$event_pipe"
  mkfifo -- "$event_pipe" || return
  curl --silent --no-buffer --fail --connect-timeout 2 --max-time "$request_deadline" \
    --max-filesize "$event_max_bytes" \
    "${base_url}/event?directory=${encoded_directory}" >"$event_pipe" &
  event_curl_pid=$!
  while IFS= read -r -n "$((event_line_max_bytes + 1))" line; do
    if (( ${#line} > event_line_max_bytes )); then
      printf 'OpenCode permission event exceeded its line-size limit.\n' >&2
      terminate_pid "$event_curl_pid"
      return 1
    fi
    [[ "$line" == data:* ]] || continue
    event=${line#data: }
    if [[ $(jq -er '.type // empty' <<<"$event" 2>/dev/null || true) == server.connected ]]; then
      : >"$event_ready"
      continue
    fi
    [[ $(jq -er '.type // empty' <<<"$event" 2>/dev/null || true) == permission.updated ]] || continue
    [[ $(jq -er '.properties.sessionID // empty' <<<"$event" 2>/dev/null || true) == "$session" ]] || continue
    permission_id=$(jq -er '.properties.id // empty' <<<"$event" 2>/dev/null || true)
    [[ -n "$permission_id" ]] || continue
    title=$(jq -er '.properties.title // .properties.type // "OpenCode action"' <<<"$event" 2>/dev/null || true)
    pattern=$(jq -er '.properties.pattern // empty | if type == "array" then join("\n") else . end' <<<"$event" 2>/dev/null || true)
    action=$(notify-send --app-name=Orbit --urgency=critical \
      --action=allow='Allow once' --action=deny=Deny \
      'Orbit requests permission' "$title${pattern:+$'\n'$pattern}" 2>/dev/null || true)
    response=reject
    [[ "$action" == allow ]] && response=once
    curl --silent --fail --connect-timeout 2 --max-time 5 --max-filesize "$api_max_bytes" \
      -X POST -H 'Content-Type: application/json' \
      -d "{\"response\":\"$response\"}" \
      "$(session_url "/permissions/$permission_id")" >/dev/null || true
  done <"$event_pipe"
  wait "$event_curl_pid" 2>/dev/null
  event_status=$?
  rm -f -- "$event_pipe"
  return "$event_status"
}

abort_request() {
  terminate_pid "$request_pid"
  if [[ -n "$session" ]]; then
    curl --silent --connect-timeout 1 --max-time 2 --max-filesize "$api_max_bytes" \
      -X POST "$(session_url /abort)" >/dev/null 2>&1 || true
  fi
  discard_session
  exit 130
}
trap abort_request INT TERM
trap cleanup EXIT

if ! start_server; then
  [[ -s "$state/server.log" ]] && /usr/bin/cat "$state/server.log" >&2
  exit 1
fi

encoded_directory=$(jq -rn --arg value "$directory" '$value | @uri')
if ! curl --silent --fail --connect-timeout 2 --max-time 10 --max-filesize "$api_max_bytes" -X POST \
  -H 'Content-Type: application/json' \
  -d '{"title":"Orbit request"}' \
  "$base_url/session?directory=$encoded_directory" >"$session_response"; then
  printf 'OpenCode did not create a session.\n' >&2
  exit 1
fi
session=$(jq -er '.id // empty' "$session_response" 2>/dev/null || true)
rm -f -- "$session_response"
if [[ -z "$session" ]]; then
  printf 'OpenCode did not create a session.\n' >&2
  exit 1
fi

handle_permissions &
permission_pid=$!
for ((attempt = 0; attempt < 20; attempt++)); do
  [[ -e "$event_ready" ]] && break
  sleep 0.1
done
if [[ ! -e "$event_ready" ]]; then
  printf 'OpenCode permission monitor did not start.\n' >&2
  exit 1
fi

body=$(jq -n --arg prompt "$prompt" --arg model "$model" --arg screenshot "$attached_screenshot" '
  {
    parts: ([{type: "text", text: $prompt}]
      + if $screenshot == "" then [] else [{
          type: "file",
          mime: "image/png",
          filename: ($screenshot | split("/") | last),
          url: ("file://" + $screenshot)
        }] end)
  }
  + if $model == "" then {} else {
      model: {
        providerID: ($model | split("/")[0]),
        modelID: ($model | split("/")[1:] | join("/"))
      }
    } end')

curl --silent --show-error --fail --connect-timeout 2 --max-time "$request_deadline" \
  --max-filesize "$api_max_bytes" -X POST \
  -H 'Content-Type: application/json' \
  -d "$body" \
  "$(session_url /message)" >"$response" &
request_pid=$!
finished_pid=""
wait -n -p finished_pid "$request_pid" "$permission_pid" 2>/dev/null
request_status=$?
if [[ "$finished_pid" == "$permission_pid" ]]; then
  terminate_pid "$request_pid"
  wait "$request_pid" 2>/dev/null || true
  request_pid=""
  printf 'OpenCode permission monitor stopped before the request completed.\n' >&2
  exit 1
fi
if (( request_status != 0 )); then
  request_pid=""
  rm -f "$response"
  exit 1
fi
request_pid=""

reply=$(jq -r '[.parts[]? | select(.type == "text") | .text] | join("\n")' "$response")
error=$(jq -r '.info.error.data.message // empty' "$response")
rm -f "$response"

if [[ -z "$reply" ]]; then
  [[ -n "$error" ]] && printf '%s\n' "$error" >&2
  exit 1
fi

printf '%s\n' "$reply"
