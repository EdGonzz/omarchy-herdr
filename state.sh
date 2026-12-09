#!/usr/bin/env bash

set -u

acknowledged_json='{}'
while (( $# > 0 )); do
  case "$1" in
    --acknowledged)
      if (( $# >= 2 )); then
        acknowledged_json="$2"
        shift 2
      else
        shift
      fi
      ;;
    *)
      shift
      ;;
  esac
done

plugin_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
hosts_file="$plugin_dir/remote-hosts"
work_dir="$(mktemp -d)" || exit 1
trap 'rm -rf -- "$work_dir"' EXIT

collect_legacy() {
  local host="$1" output_file="$2" response
  if [[ -z $host ]]; then
    response="$(timeout 2s herdr agent list 2>/dev/null)" || return
  else
    response="$(timeout 3s ssh -o BatchMode=yes -o ConnectTimeout=2 -o ConnectionAttempts=1 -- "$host" herdr agent list 2>/dev/null)" || return
  fi
  jq -ce --arg host "$host" '.result.agents | select(type == "array") | map({
    name: (.name // ((.cwd // "") | rtrimstr("/") | split("/") | last) // .pane_id // "Agent"),
    status: (.agent_status // "unknown"), paneId: (.pane_id // ""),
    cwd: (.cwd // ""), host: $host, session: "default", backend: "herdr", statusMs: null
  })' <<< "$response" > "$output_file" 2>/dev/null || { rm -f -- "$output_file"; return 1; }
  touch "$output_file.online"
}

# The profile owning this session's core state directory. `hc` names it after the
# socket it exports, and falls back to "default" for the usual single-profile install.
core_state_dir() {
  local profile="default"
  if [[ -n ${HC_TERMINAL_SOCKET:-} ]]; then
    profile="$(basename -- "${HC_TERMINAL_SOCKET%/}" .sock)"
  fi
  [[ -n $profile ]] || profile="default"
  printf '%s/herdr-core/%s\n' "${XDG_STATE_HOME:-$HOME/.local/state}" "$profile"
}

# `ls --json` reports no per-terminal timestamp, so read it from the core state file:
# address -> {state, ms}. Read-only, and a missing, partial or foreign file yields {}.
collect_status_times() {
  local state_file
  state_file="$(core_state_dir)/terminals.json"
  [[ -r $state_file ]] || { printf '{}\n'; return 0; }
  jq -c '(.terminals // {}) | if type != "object" then {} else
      with_entries(
        (.value | select(type == "object")) as $t |
        ($t.status | if type == "object" then .state else . end) as $state |
        select(($t.address | type) == "string" and $t.address != "")
        | select(($state | type) == "string" and $state != "")
        | select(($t.status_ms | type) == "number")
        | {key: $t.address, value: {state: $state, ms: $t.status_ms}})
      end' \
    "$state_file" 2>/dev/null || printf '{}\n'
}

collect_core() {
  local core response status_times
  for core in herdr-core hc; do
    command -v "$core" >/dev/null 2>&1 || continue
    # ls starts a server on demand; polling must leave a stopped core stopped.
    timeout 1s "$core" server status --json >/dev/null 2>&1 || continue
    response="$(timeout 2s "$core" ls --json 2>/dev/null)" || continue
    status_times="$(collect_status_times)" || status_times='{}'
    [[ -n $status_times ]] || status_times='{}'
    jq -ce --argjson times "$status_times" '
      .terminals | select(type == "array") | map(
        select((.state // "live") == "live") |
        (.status | if type == "object" then .state else . end) as $status |
        select(($status | type) == "string" and $status != "") |
        select((.address | type) == "string" and .address != "") |
        (.foreground.cwd // .cwd // "") as $cwd |
        ($times[.address] // null) as $time |
        {
          name: (.name // .where // (if $cwd != "" then ($cwd | rtrimstr("/") | split("/") | last) else .address end)),
          status: $status, terminalId: .address, paneId: "", cwd: $cwd,
          host: (.address | split("/") | .[0:-1] | join("/")),
          session: "default", backend: "core",
          # Only when the state file still describes this exact status; otherwise the
          # age would belong to a different state and must not be shown.
          statusMs: (if ($time | type) == "object" and $time.state == $status then $time.ms else null end)
        }
      )' <<< "$response" > "$work_dir/core.json" 2>/dev/null || { rm -f -- "$work_dir/core.json"; continue; }
    remote_enabled="$(jq -r --slurpfile agents "$work_dir/core.json" '
      (if (.machines | type) == "array" then (.machines | length > 0) else false end)
      or any($agents[0][]; .host != "")' <<< "$response")"
    touch "$work_dir/core.json.online"
    return 0
  done
  return 1
}

remote_enabled=false
# Core already aggregates its registered machines. Do not mix in the old server's
# stale agents or poll those machines a second time through remote-hosts.
if ! collect_core; then
  collect_legacy "" "$work_dir/local.json" &
  local_pid=$!
  remote_pids=()
  host_index=0
  if [[ -r $hosts_file ]]; then
    while IFS= read -r host || [[ -n $host ]]; do
      host="${host%%#*}"
      host="${host//[[:space:]]/}"
      [[ -n $host ]] || continue
      remote_enabled=true
      collect_legacy "$host" "$work_dir/remote-$host_index.json" &
      remote_pids+=("$!")
      host_index=$((host_index + 1))
    done < "$hosts_file"
  fi
  wait "$local_pid" 2>/dev/null || true
  for pid in "${remote_pids[@]}"; do wait "$pid" 2>/dev/null || true; done
fi

any_online=false
compgen -G "$work_dir/*.online" >/dev/null && any_online=true
mapfile -t result_files < <(find "$work_dir" -maxdepth 1 -type f -name '*.json' -print)
if (( ${#result_files[@]} == 0 )); then agents='[]'; else agents="$(jq -cs 'add // []' "${result_files[@]}")"; fi

acknowledged="$(jq -ce 'if type == "object" then . else {} end' <<< "$acknowledged_json" 2>/dev/null)" || acknowledged='{}'

jq -cn --argjson online "$any_online" --argjson remoteEnabled "$remote_enabled" --argjson agents "$agents" --argjson acknowledged "$acknowledged" '
  def rank: if .status == "blocked" or .status == "error" then 0 elif .status == "working" then 1 elif .status == "done" then 2 elif .status == "idle" then 3 else 4 end;
  def agent_key: "\(.backend // "herdr")|\(.host // "")|\(if (.terminalId // "") != "" then .terminalId elif (.paneId // "") != "" then .paneId else (.name // "") end)";
  def needs_attention: .status | IN("blocked", "error", "done");
  def same_attention($cur; $ack):
    ($ack | type) == "object"
    and $ack.status == $cur.status
    and ($cur.statusMs == null or $ack.statusMs == null or $cur.statusMs == $ack.statusMs);
  ($online or ($agents | length > 0)) as $isOnline |
  ($agents | map(select(.status == "blocked")) | length) as $blocked |
  ($agents | map(select(.status == "error")) | length) as $errors |
  ($agents | map(select(.status == "done")) | length) as $done |
  ($agents | map(select(needs_attention) | {key: agent_key, value: {status: .status, statusMs: .statusMs}}) | from_entries) as $attention |
  ($attention | with_entries(
    select(same_attention(.value; $acknowledged[.key])) |
    .value.statusMs = ($acknowledged[.key].statusMs // .value.statusMs)
  )) as $prunedAck |
  ($attention | to_entries | map(select($prunedAck[.key] == null))) as $unacknowledged |
  (if ($isOnline | not) or ($unacknowledged | length == 0) then null
   elif ($blocked > 0 or $errors > 0) then "blocked"
   else "done" end) as $reminderSound |
  {online: $isOnline, remoteEnabled: $remoteEnabled,
   total: ($agents | length),
   working: ($agents | map(select(.status == "working")) | length),
   blocked: $blocked,
   errors: $errors,
   done: $done,
   idle: ($agents | map(select(.status == "idle")) | length),
   unknown: ($agents | map(select(.status | IN("working", "blocked", "error", "done", "idle") | not)) | length),
   reminder: {sound: $reminderSound, attention: $attention, acknowledged: $prunedAck},
   agents: ($agents | sort_by(rank, .host, .cwd))}'
