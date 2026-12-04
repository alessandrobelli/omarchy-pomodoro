#!/bin/bash
# TickTick Open API helper for the pomodoro widget.
#
# Every request arrives as one line of JSON on stdin, so nothing private
# (search text, task and list ids, focus records) shows up in the process
# list. The command name is the only argument:
#
#   ticktick.sh account    (no input)                      the current account's fingerprint (see acct below)
#   ticktick.sh search     {"keywords": "..."}             matching undone tasks as [{id, projectId, title, project, acct}]
#   ticktick.sh upcoming   (no input)                      undone tasks due in the next two weeks, same shape
#   ticktick.sh focus      {"acct": .., "record": {..}}    log a focus record for the account its session started
#                                                          under: ok, queued (retried with the next one, or kept for
#                                                          its own account), auth (token refused, kept), rejected
#                                                          (dropped) or no-account (session has no account, dropped)
#   ticktick.sh complete   {"projectId": .., "taskId": .., "acct": ..}
#                                                          mark a task done; other-account if it isn't this account's
#
# The token, request bodies and list names likewise reach curl and jq through
# owner-only files in a private temporary directory, never through argv.

set -uo pipefail
umask 077

API="https://api.ticktick.com/open/v1"
TOKEN_FILE="$HOME/.config/omarchy/ticktick-token"
QUEUE="$HOME/.local/state/omarchy/pomodoro-ticktick-queue.jsonl"
MAX_BYTES=$((4 * 1024 * 1024)) # the biggest TickTick response read; anything larger is refused
MAX_LIST=98304                 # the biggest task list handed to the widget (30 rows of capped fields fit easily)

[[ -r $TOKEN_FILE ]] || { echo "no-token"; exit 2; }
token=$(tr -d '[:space:]' <"$TOKEN_FILE")
[[ $token =~ ^[A-Za-z0-9._-]+$ ]] || { echo "no-token"; exit 2; }
# Which account a session, task or queued record belongs to: a short fingerprint of the token
# (not the token). The widget binds each focus session and picked task to it, and records are
# only ever sent with the token they belong to, so switching TickTick accounts can't send one
# account's focus history or task ids to another.
acct=$(printf '%s' "$token" | sha256sum | cut -c1-16)
export ACCT=$acct   # handed to jq through the environment, never as an argument

if [[ ${1:-} == account ]]; then
  echo "$acct"
  exit 0
fi

# Private scratch folder: XDG_RUNTIME_DIR, or the user's state folder (never the shared /tmp).
scratch=${XDG_RUNTIME_DIR:-$HOME/.local/state/omarchy}
mkdir -p "$scratch" || { echo "error"; exit 1; }
work=$(mktemp -d "$scratch/pomodoro-ticktick.XXXXXX") || { echo "error"; exit 1; }
trap 'rm -rf "$work"' EXIT

# One line of JSON from the widget; "{}" when there is none.
request="{}"
if [[ ${1:-} != upcoming ]]; then
  IFS= read -r -t 5 request || true
  jq -e 'type == "object"' >/dev/null 2>&1 <<<"$request" || request="{}"
fi

# api METHOD PATH [BODY] -> prints the response body, then the HTTP code on its own last line.
# The body is read through head, so at most MAX_BYTES+1 bytes are ever kept: a bigger
# response stops the transfer and fails, instead of filling memory.
# URL, token and body all go through a curl config file, so the command line
# only ever shows that file's path.
api() {
  local config=$work/curl.conf
  {
    printf 'url = "%s%s"\n' "$API" "$2"
    printf 'request = "%s"\n' "$1"
    printf 'header = "Authorization: Bearer %s"\n' "$token"
    if [[ -n ${3:-} ]]; then
      printf '%s' "$3" >"$work/body"
      printf 'header = "Content-Type: application/json"\n'
      printf 'data-binary = "@%s"\n' "$work/body"
    fi
  } >"$config"
  : >"$work/headers"
  curl -sS --max-time 15 --max-filesize "$MAX_BYTES" -D "$work/headers" -K "$config" \
    | head -c $((MAX_BYTES + 1)) >"$work/response"
  local rc=${PIPESTATUS[0]} size code
  size=$(stat -c %s "$work/response")
  ((size <= MAX_BYTES)) || return 1
  ((rc == 0)) || return 1
  code=$(awk '/^HTTP\//{c=$2} END{print c}' "$work/headers")
  [[ -n $code ]] || return 1
  cat "$work/response"
  printf '\n%s' "$code"
}

# Project names for labelling tasks, saved as {id: name} in a private file, each name capped.
save_projects() {
  local out
  out=$(api GET /project) || { echo '{}' >"$work/names"; return; }
  if [[ ${out##*$'\n'} == 200 ]]; then
    sed '$d' <<<"$out" | jq -c 'map({(.id // "" | tostring): (.name // "" | tostring | .[:100])}) | add // {}' >"$work/names" \
      || echo '{}' >"$work/names"
  else
    echo '{}' >"$work/names"
  fi
}

# Turn a task array (stdin) into the slim shape the widget reads: at most 30 rows, every
# field capped, and the whole result checked against MAX_LIST before anything is printed,
# so the widget never has to hold more than that.
slim_tasks() {
  save_projects
  jq -c --slurpfile names "$work/names" \
    '($names[0] // {}) as $names
     | [.[] | select(.status == 0 or .status == null)] | .[:30]
     | map((.projectId // "" | tostring) as $p
        | {id: (.id // "" | tostring | .[:64]),
           projectId: ($p | .[:64]),
           title: (.title // "" | tostring | .[:300]),
           project: (($names[$p] // (if $p | startswith("inbox") then "Inbox" else "" end)) | .[:100]),
           acct: $ENV.ACCT})' \
    >"$work/tasks" || { echo "error"; return 1; }
  (($(stat -c %s "$work/tasks") <= MAX_LIST)) || { echo "error"; return 1; }
  cat "$work/tasks"
}

# post_focus RECORD -> 0 sent, 1 worth retrying (network, 5xx, rate limit),
# 2 refused for good (the record itself, e.g. a deleted task), 3 token refused.
post_focus() {
  local out code
  out=$(api POST /focus "$1") || return 1
  code=${out##*$'\n'}
  case $code in
  200 | 201) return 0 ;;
  401 | 403) return 3 ;;
  429) return 1 ;;
  4??) return 2 ;;
  *) return 1 ;;
  esac
}

# One queue line: {"acct": fingerprint, "record": focus record}. The record goes to jq on stdin
# and the account through the environment, so neither shows up in the process list.
queue_line() { ACCT=$2 jq -c '{acct: $ENV.ACCT, record: .}' <<<"$1"; }

# queue RECORD ACCOUNT: append it, keeping only the newest QUEUE_MAX lines, so records
# waiting for an account that never comes back can't grow the file without end.
QUEUE_MAX=1000
queue() {
  queue_line "$1" "$2" >>"$QUEUE"
  if (($(wc -l <"$QUEUE") > QUEUE_MAX)); then
    tail -n "$QUEUE_MAX" "$QUEUE" >"$QUEUE.tmp" && mv -f "$QUEUE.tmp" "$QUEUE"
  fi
}

# Sends what's queued for the current account. Records queued with another token
# (or by an older version, with no account) stay in the queue unsent. Sets
# token_refused and stops at the first 401/403, keeping the rest; drops records
# TickTick refuses for good.
token_refused=0
flush_queue() {
  [[ -s $QUEUE ]] || return 0
  local remaining=() line status owner record
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    owner=$(jq -r 'if type == "object" and (.acct | type) == "string" then .acct else "" end' <<<"$line" 2>/dev/null)
    if [[ $owner != "$acct" ]] || ((token_refused)); then remaining+=("$line"); continue; fi
    record=$(jq -c '.record' <<<"$line")
    post_focus "$record"
    status=$?
    case $status in
    1) remaining+=("$line") ;;
    3) token_refused=1; remaining+=("$line") ;;
    esac
  done <"$QUEUE"
  # Written aside and moved into place, so a kill mid-write can't truncate the queue.
  if ((${#remaining[@]})); then
    printf '%s\n' "${remaining[@]}" >"$QUEUE.tmp" && mv -f "$QUEUE.tmp" "$QUEUE"
  else
    rm -f "$QUEUE"
  fi
}

case "${1:-}" in
search)
  body=$(jq -c '{keywords: (.keywords // "" | tostring), status: [0]}' <<<"$request")
  out=$(api POST /task/search "$body") || { echo "error"; exit 1; }
  [[ ${out##*$'\n'} == 200 ]] || { echo "error"; exit 1; }
  sed '$d' <<<"$out" | slim_tasks || exit 1
  ;;
upcoming)
  body=$(jq -cn --arg s "$(date +%Y-%m-%dT00:00:00%z)" --arg e "$(date -d '+13 days' +%Y-%m-%dT23:59:59%z)" \
    '{startDate: $s, endDate: $e}')
  out=$(api POST /task/undone "$body") || { echo "error"; exit 1; }
  [[ ${out##*$'\n'} == 200 ]] || { echo "error"; exit 1; }
  sed '$d' <<<"$out" | slim_tasks || exit 1
  ;;
focus)
  owner=$(jq -r 'if (.acct | type) == "string" then .acct else "" end' <<<"$request")
  record=$(jq -c 'if (.record | type) == "object" then .record else {} end' <<<"$request")
  [[ $record != "{}" ]] || { echo "bad-record"; exit 1; }
  # A session with no account (started before the token was set, or by an older
  # version) is never sent: there is no way to tell whose time it is.
  [[ $owner =~ ^[0-9a-f]{16}$ ]] || { echo "no-account"; exit 1; }
  mkdir -p "$(dirname "$QUEUE")"
  # One sender at a time: two at once would post the same queued records
  # twice, or rewrite the queue over a line the other just added.
  exec 9>>"$QUEUE.lock"
  flock 9
  # Started under another token: kept for that account, sent only once it's back.
  if [[ $owner != "$acct" ]]; then
    queue "$record" "$owner"
    echo "other-account"
    exit 1
  fi
  flush_queue
  if ((token_refused)); then
    queue "$record" "$acct"
    echo "auth"
    exit 1
  fi
  post_focus "$record"
  case $? in
  0) echo "ok" ;;
  2) echo "rejected"; exit 1 ;;
  3) queue "$record" "$acct"; echo "auth"; exit 1 ;;
  *) queue "$record" "$acct"; echo "queued" ;;
  esac
  ;;
complete)
  project=$(jq -r '.projectId // ""' <<<"$request")
  task=$(jq -r '.taskId // ""' <<<"$request")
  owner=$(jq -r 'if (.acct | type) == "string" then .acct else "" end' <<<"$request")
  [[ $project =~ ^[A-Za-z0-9]+$ && $task =~ ^[A-Za-z0-9]+$ ]] || { echo "bad-id"; exit 1; }
  # A task picked under another token (or by an older version) belongs to another account.
  [[ $owner == "$acct" ]] || { echo "other-account"; exit 1; }
  out=$(api POST "/project/$project/task/$task/complete") || { echo "error"; exit 1; }
  [[ ${out##*$'\n'} =~ ^20[01]$ ]] || { echo "error"; exit 1; }
  echo "ok"
  ;;
*)
  echo "usage: ticktick.sh search|upcoming|focus|complete  (request as one JSON line on stdin)" >&2
  exit 1
  ;;
esac
