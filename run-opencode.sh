#!/usr/bin/env bash
set -uo pipefail

prompt=$(cat)
model=${1-}
screenshot=${3-}
permission_mode=${4-normal}
runtime=${XDG_RUNTIME_DIR:-/tmp}
state="$runtime/orbit-opencode-server-v2"
legacy_state="$runtime/orbit-opencode-server"
data="$state/data"
workspace="$state/workspace"
base_url="http://127.0.0.1:4097"
directory=$workspace
opencode=$(command -v opencode || true)
if [[ -z "$opencode" && -x "$HOME/.local/share/mise/installs/opencode/latest/opencode" ]]; then
  opencode="$HOME/.local/share/mise/installs/opencode/latest/opencode"
fi
session=""
request_pid=""
permission_pid=""
event_ready="$state/events-$$.ready"
attached_screenshot=""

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
  curl --silent --fail --max-time 1 "$base_url/global/health" >/dev/null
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

start_server() {
  (
    flock 9

    if legacy_pid=$(managed_server_pid "$legacy_state/server.pid"); then
      kill "$legacy_pid" 2>/dev/null || true
      for ((attempt = 0; attempt < 20; attempt++)); do
        kill -0 "$legacy_pid" 2>/dev/null || break
        sleep 0.1
      done
    fi

    if server_ready; then
      managed_server_pid "$state/server.pid" >/dev/null && exit 0
      printf 'Port 4097 is already used by a server Orbit did not start.\n' >&2
      exit 1
    fi

    if old_pid=$(managed_server_pid "$state/server.pid"); then
      kill "$old_pid" 2>/dev/null || true
    fi

    nohup env \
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
  curl --silent --max-time 2 -X DELETE "$(session_url)" >/dev/null 2>&1 || true
  session=""
}

cleanup() {
  [[ -z "$permission_pid" ]] || kill "$permission_pid" 2>/dev/null || true
  discard_session
  rm -f -- "$event_ready"
  [[ -z "$attached_screenshot" ]] || rm -f -- "$attached_screenshot"
}

handle_permissions() {
  local line event permission_id title pattern action response
  curl --silent --no-buffer --fail "${base_url}/event?directory=${encoded_directory}" |
    while IFS= read -r line; do
      [[ "$line" == data:* ]] || continue
      event=${line#data: }
      if [[ $(jq -r '.type // empty' <<<"$event") == server.connected ]]; then
        : >"$event_ready"
        continue
      fi
      [[ $(jq -r '.type // empty' <<<"$event") == permission.updated ]] || continue
      [[ $(jq -r '.properties.sessionID // empty' <<<"$event") == "$session" ]] || continue
      permission_id=$(jq -r '.properties.id // empty' <<<"$event")
      title=$(jq -r '.properties.title // .properties.type // "OpenCode action"' <<<"$event")
      pattern=$(jq -r '.properties.pattern // empty | if type == "array" then join("\n") else . end' <<<"$event")
      if [[ "$permission_mode" == full ]]; then
        response=always
      else
        action=$(notify-send --app-name=Orbit --urgency=critical \
          --action=allow='Allow once' --action=deny=Deny \
          'Orbit requests permission' "$title${pattern:+$'\n'$pattern}" 2>/dev/null || true)
        response=reject
        [[ "$action" == allow ]] && response=once
      fi
      curl --silent --fail -X POST -H 'Content-Type: application/json' \
        -d "{\"response\":\"$response\"}" \
        "$(session_url "/permissions/$permission_id")" >/dev/null || true
    done
}

abort_request() {
  [[ -n "$request_pid" ]] && kill "$request_pid" 2>/dev/null || true
  if [[ -n "$session" ]]; then
    curl --silent --max-time 2 -X POST "$(session_url /abort)" >/dev/null 2>&1 || true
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
session=$(curl --silent --fail -X POST \
  -H 'Content-Type: application/json' \
  -d '{"title":"Orbit request"}' \
  "$base_url/session?directory=$encoded_directory" | jq -r '.id // empty')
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

response="$state/response-$$.json"
curl --silent --show-error --fail -X POST \
  -H 'Content-Type: application/json' \
  -d "$body" \
  "$(session_url /message)" >"$response" &
request_pid=$!
if ! wait "$request_pid"; then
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
