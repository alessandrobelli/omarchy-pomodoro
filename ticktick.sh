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
#                                                          under. The record is saved to the queue on disk first,
#                                                          then the queue is sent oldest first. Answers: ok, queued
#                                                          (kept, retried with the next one), other-account (kept for
#                                                          its own account), auth (token refused, kept), rejected
#                                                          (refused for good, dropped), no-account (session has no
#                                                          account, not sent) or save-failed (couldn't be saved:
#                                                          lost); " dropped:N" is added when N older queued records
#                                                          were refused for good and dropped.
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
# Scratch folders a killed helper (SIGKILL skips the EXIT trap) left behind still
# hold a curl config with the token: remove this user's ones older than ten minutes.
find "$scratch" -maxdepth 1 -type d -name 'pomodoro-ticktick.*' -user "$(id -u)" -mmin +10 \
  -exec rm -rf {} + 2>/dev/null
work=$(mktemp -d "$scratch/pomodoro-ticktick.XXXXXX") || { echo "error"; exit 1; }
trap 'rm -rf "$work"' EXIT
# Bash backs big here-strings with temporary files; keep those in the private folder too.
export TMPDIR=$work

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
  # Only the URL (task ids) and the token go in the config file; their characters are
  # checked above, so neither can break its quoting. File paths aren't secret and go
  # as arguments. -q first: a ~/.curlrc can't add tracing, proxies or redirects.
  local config=$work/curl.conf data=()
  {
    printf 'url = "%s%s"\n' "$API" "$2"
    printf 'request = "%s"\n' "$1"
    printf 'header = "Authorization: Bearer %s"\n' "$token"
  } >"$config"
  if [[ -n ${3:-} ]]; then
    printf '%s' "$3" >"$work/body"
    data=(-H "Content-Type: application/json" --data-binary "@$work/body")
  fi
  : >"$work/headers"
  curl -q -sS --max-time 15 --max-filesize "$MAX_BYTES" -D "$work/headers" -K "$config" "${data[@]}" \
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

# post_focus RECORD -> 0 sent, 1 worth retrying later (network, 5xx, rate limit, timeout),
# 2 refused for good (the record itself), 3 token refused.
post_focus() {
  local out code
  out=$(api POST /focus "$1") || return 1
  code=${out##*$'\n'}
  case $code in
  200 | 201) return 0 ;;
  401 | 403) return 3 ;;
  408 | 409 | 425 | 429) return 1 ;;
  4??) return 2 ;;
  *) return 1 ;;
  esac
}

# send_record RECORD -> like post_focus, but a record refused for good while it names a task
# (deleted since, say) is tried once more without the task, so the time itself isn't lost.
send_record() {
  post_focus "$1"
  local status=$?
  if ((status == 2)) && jq -e 'has("taskId")' >/dev/null <<<"$1"; then
    post_focus "$(jq -c 'del(.taskId)' <<<"$1")"
    status=$?
  fi
  return $status
}

# ---- The queue: one JSON line per unsent record, {"acct", "id", "record"}.
#
# Every finished session is appended (and flushed to disk) before anything is sent, then
# the queue is sent oldest first, one record at a time, each removed from the file as soon
# as TickTick has it. So a kill, a restart or a full disk at any point loses nothing and
# resends at most the one record in flight. Sending stops at the first failure worth
# retrying (network, rate limit), so an unreachable TickTick costs one try, not one per
# queued record.
#
# Two locks: QUEUE.lock (fd 9) guards each read-modify-write of the file and is only held
# for a moment; QUEUE.send (fd 8) lets one helper send at a time, so no record is posted
# twice by two senders. Records, ids and accounts reach jq on stdin or through the
# environment, never as arguments.
QUEUE_MAX=1000
QDIR=$(dirname "$QUEUE")

sync_dir() { sync "$QDIR" 2>/dev/null || true; }

# rewrite_queue COMMAND...: the command reads the queue on stdin; only if it finishes cleanly
# does its output, flushed to disk, replace the queue (and the folder is flushed). Any
# failure leaves the old file as it was: a resend beats a loss.
rewrite_queue() {
  if ! "$@" <"$QUEUE" >"$QUEUE.tmp" || ! sync "$QUEUE.tmp"; then rm -f "$QUEUE.tmp"; return 1; fi
  if [[ -s $QUEUE.tmp ]]; then mv -f "$QUEUE.tmp" "$QUEUE" || { rm -f "$QUEUE.tmp"; return 1; }
  else rm -f "$QUEUE.tmp" "$QUEUE"; fi
  sync_dir
}

# queue_add RECORD ACCOUNT ID: append one line under the file lock; succeeds only once the
# line is on disk. A failed append is cut back off, so it can't corrupt the next line.
queue_add() {
  local line size rc=0
  line=$(QA=$2 QI=$3 jq -c '{acct: $ENV.QA, id: $ENV.QI, record: .}' <<<"$1") && [[ -n $line ]] || return 1
  flock 9
  size=0; [[ -e $QUEUE ]] && size=$(stat -c %s "$QUEUE")
  # An older version's interrupted write may have left a line without its newline.
  if ((size > 0)) && [[ -n $(tail -c 1 "$QUEUE") ]]; then line=$'\n'$line; fi
  if printf '%s\n' "$line" >>"$QUEUE" && sync "$QUEUE" && [[ $(tail -n 1 "$QUEUE") == "${line#$'\n'}" ]]; then
    sync_dir
    # Over the cap, the oldest lines go (the record just added is the newest, so it stays).
    if (($(wc -l <"$QUEUE") > QUEUE_MAX)); then rewrite_queue tail -n "$QUEUE_MAX"; fi
  else
    truncate -s "$size" "$QUEUE" 2>/dev/null
    rc=1
  fi
  flock -u 9
  return $rc
}

# next_record: under the file lock, tidy the queue (lines from older versions: a bare record
# has no account and can never be sent, so it goes; one with an account but no id gets an
# id) and print the oldest line for the current account, or nothing.
next_record() {
  local out
  flock 9
  if [[ -s $QUEUE ]]; then
    NOW=$(date +%s%N) rewrite_queue jq -cR 'try fromjson catch null
        | select(type == "object" and (.acct | type) == "string" and (.record | type) == "object")
        | if (.id | type) == "string" then . else .id = "old-\(input_line_number)-\($ENV.NOW)" end'
    out=$(jq -cR 'try fromjson catch null | select(type == "object" and .acct == $ENV.ACCT)' <"$QUEUE" | head -n 1)
  fi
  flock -u 9
  printf '%s' "${out:-}"
}

# drop_record ID: under the file lock, remove that line (sent, or refused for good).
drop_record() {
  flock 9
  [[ -s $QUEUE ]] && RID=$1 rewrite_queue jq -cR 'try fromjson catch null | select(type == "object" and .id != $ENV.RID)'
  flock -u 9
}

# send_queue: sends the current account's queued records, oldest first. Sets sent_ids,
# dropped_ids, token_refused; stops at the first retryable failure, a refused token, or a
# TERM/INT/HUP (bash runs the trap once the request in flight has finished, so that
# record's outcome is still written down).
sent_ids=" " dropped_ids=" " token_refused=0 stop=0
send_queue() {
  local line id record status
  trap 'stop=1' TERM INT HUP
  while ((!stop)); do
    line=$(next_record)
    [[ -n $line ]] || break
    id=$(jq -r '.id' <<<"$line")
    record=$(jq -c '.record' <<<"$line")
    send_record "$record"
    status=$?
    case $status in
    0) drop_record "$id"; sent_ids+="$id " ;;
    2) drop_record "$id"; dropped_ids+="$id " ;;
    3) token_refused=1; break ;;
    *) break ;;
    esac
  done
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
  # A session with no account (started before the token was set, its account never
  # confirmed, or from an older version) is never sent: there's no telling whose time it is.
  [[ $owner =~ ^[0-9a-f]{16}$ ]] || { echo "no-account"; exit 1; }
  mkdir -p "$QDIR" || { echo "save-failed"; exit 1; }
  exec 9>>"$QUEUE.lock" 8>>"$QUEUE.send" || { echo "save-failed"; exit 1; }
  id=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
  # Saved before anything else: from here on, nothing short of losing the disk loses it.
  queue_add "$record" "$owner" "$id" || { echo "save-failed"; exit 1; }
  # Started under another token: kept for that account, sent only once it's back.
  [[ $owner == "$acct" ]] || { echo "other-account"; exit 1; }
  # Another helper still sending (one left over from a restart) will take this record too.
  flock -w 20 8 || { echo "queued"; exit 0; }
  send_queue
  others=0
  for d in $dropped_ids; do [[ $d == "$id" ]] || others=$((others + 1)); done
  extra=""; ((others > 0)) && extra=" dropped:$others"
  if [[ $sent_ids == *" $id "* ]]; then echo "ok$extra"
  elif [[ $dropped_ids == *" $id "* ]]; then echo "rejected$extra"; exit 1
  elif ((token_refused)); then echo "auth$extra"; exit 1
  else echo "queued$extra"
  fi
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
