#!/bin/bash
# TickTick Open API helper for the pomodoro widget.
#
# Every request arrives as one line of JSON on stdin, so nothing private
# (search text, task and list ids, focus records) shows up in the process
# list. The command name is the only argument:
#
#   ticktick.sh present    (no input)                      "yes" or "no": is there a usable token file
#   ticktick.sh account    (no input)                      "<fingerprint> <ms>": the current account (see acct below)
#                                                          and when the token file last changed (its ctime, ms)
#   ticktick.sh search     {"keywords": "..."}             matching undone tasks as [{id, projectId, title, project, acct}]
#   ticktick.sh upcoming   (no input)                      undone tasks due in the next two weeks, same shape
#   ticktick.sh focus      {"acct": .., "record": {..}}    log a focus record for the account its session started
#                                                          under. The record is saved to the queue on disk first,
#                                                          then the queue is sent oldest first. Answers: ok, queued
#                                                          (kept, retried with the next one), saved (kept, another
#                                                          helper is sending), other-account (kept for its own
#                                                          account), no-token (kept: no usable token right now),
#                                                          auth (token refused, kept), rejected (refused for good,
#                                                          dropped), no-account (session has no account, not sent),
#                                                          save-failed (couldn't be saved: lost) or save-unsure
#                                                          (saving failed and couldn't be cleanly undone). Extra
#                                                          words: " dropped:N" (N older queued records refused for
#                                                          good and dropped), " evicted:N" (N oldest records pushed
#                                                          out by the 1,000 cap), " stuck" (the queue file can't be
#                                                          updated, so nothing more is sent until it can).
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

# The token file's identity and change time (ctime, which nothing can set back), for the
# link itself and for what it points to (switching accounts by re-pointing a symlink
# changes only the link's), taken before and after reading it: a token swapped while it's
# being read isn't trusted.
token_stamp() { stat -c '%d:%i:%.3Z' "$TOKEN_FILE" 2>/dev/null && stat -Lc '%d:%i:%.3Z' "$TOKEN_FILE" 2>/dev/null; }

# read_plain PATH MAX [MASK]: prints a file's content, but only if it is a regular file
# (or a link to one) that belongs to this user, holds at most MAX bytes and has none of
# the MASK permission bits set. The checks are made on the open file itself, so it can't
# be swapped in between, at most MAX bytes are read whatever it turns out to be, and the
# whole read is timed, so a pipe or a device in its place can't stall the helper.
read_plain() {
  timeout 5 bash -c '
    [[ -f $1 && -O $1 ]] || exit 1
    exec 3<"$1" || exit 1
    read -r mode owner size < <(stat -Lc "%f %u %s" /proc/self/fd/3) || exit 1
    (((0x$mode & 0170000) == 0100000 && owner == EUID && size <= $2 && (0x$mode & $3) == 0)) || exit 1
    head -c "$2" <&3' _ "$1" "$2" "${3:-0}" 2>/dev/null
}

# plain_or_absent PATH MAX: a file this helper is about to open is either not there yet or
# a regular file (not a link) of this user's, at most MAX bytes.
plain_or_absent() {
  local size
  [[ -e $1 || -L $1 ]] || return 0
  [[ -f $1 && ! -L $1 && -O $1 ]] || return 1
  size=$(stat -c %s "$1" 2>/dev/null) && [[ -n $size ]] && ((size <= $2))
}

# The token file has to be private, as the README asks: a regular file of this user's,
# closed to group and others (mode 600 or 400), and small. Anything else is "no token".
token="" acct="" stamp=""
stamp=$(token_stamp) || stamp=""
token=$(read_plain "$TOKEN_FILE" 4096 077 | tr -d '[:space:]') || token=""
[[ $token =~ ^[A-Za-z0-9._-]{1,1024}$ ]] || token=""
if [[ ${1:-} == present ]]; then
  [[ -n $token ]] && echo "yes" || echo "no"
  exit 0
fi
# A finished session is saved even without a usable token (say, while the file is being
# rewritten); everything else needs one.
[[ -n $token || ${1:-} == focus ]] || { echo "no-token"; exit 2; }
# Which account a session, task or queued record belongs to: a short fingerprint of the token
# (not the token). The widget binds each focus session and picked task to it, and records are
# only ever sent with the token they belong to, so switching TickTick accounts can't send one
# account's focus history or task ids to another.
[[ -z $token ]] || acct=$(printf '%s' "$token" | sha256sum | cut -c1-16)
export ACCT=$acct   # handed to jq through the environment, never as an argument

if [[ ${1:-} == account ]]; then
  # With the moment the token file last changed, so the widget can tell whether this token
  # was already in place when its session started (if not, the session gets no account).
  [[ -n $stamp && $(token_stamp) == "$stamp" ]] || { echo "changing"; exit 1; }
  changed=0
  while read -r st; do c=${st##*:}; c=${c/./}; ((10#$c > changed)) && changed=$((10#$c)); done <<<"$stamp"
  # A change time in the future (the clock was stepped back) can't be placed: no account.
  ((changed <= $(date +%s%3N) + 1000)) || { echo "changing"; exit 1; }
  echo "$acct $changed"
  exit 0
fi

# Private scratch folder: XDG_RUNTIME_DIR, or the user's state folder (never the shared /tmp).
scratch=${XDG_RUNTIME_DIR:-$HOME/.local/state/omarchy}
mkdir -p "$scratch" || { echo "error"; exit 1; }
# Scratch folders a killed helper (SIGKILL skips the EXIT trap) left behind still hold a
# curl config with the token. Each live helper holds a lock on its folder's .alive file, so
# only folders nobody holds (older than a minute, so one being set up is left alone) go.
for d in "$scratch"/pomodoro-ticktick.*/; do
  [[ -d $d && -O $d && ! -L ${d%/} ]] || continue
  [[ -n $(find "$d" -maxdepth 0 -mmin +1) ]] || continue
  if [[ -e $d.alive ]]; then
    flock -n "$d.alive" rm -rf "$d" 2>/dev/null
  else
    rm -rf "$d" 2>/dev/null
  fi
done
work=$(mktemp -d "$scratch/pomodoro-ticktick.XXXXXX") || { echo "error"; exit 1; }
trap 'rm -rf "$work"' EXIT
exec 7>"$work/.alive" && flock -n 7 || { echo "error"; exit 1; }
# Bash backs big here-strings with temporary files; keep those in the private folder too.
export TMPDIR=$work

# Every JSON text read here (a request, a TickTick response) has to be exactly one JSON
# value: jq would otherwise run its filter once per value and report on the last one, so
# a response made of several values, or with something after the first, could pass for a
# well-formed one. Used with jq -s.
ONE_JSON='if length == 1 then .[0] else error("not exactly one JSON value") end'

# One line of JSON from the widget; "{}" when there is none.
request="{}"
if [[ ${1:-} != upcoming ]]; then
  # At most 64 KB of it, and exactly one JSON object (ONE_JSON below).
  IFS= read -r -t 5 -n 65536 request || true
  request=$(jq -cs "$ONE_JSON"' | if type == "object" then . else error("not an object") end' 2>/dev/null <<<"$request") \
    && [[ -n $request ]] || request="{}"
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
  size=$(stat -c %s "$work/response") && [[ -n $size ]] || return 1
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
    sed '$d' <<<"$out" | jq -cs "$ONE_JSON"' | if type == "array" then . else error("not a list") end
        | map(select(type == "object") | {(.id // "" | tostring): (.name // "" | tostring | .[:100])}) | add // {}' 2>/dev/null >"$work/names" \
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
  jq -cs --slurpfile names "$work/names" \
    "$ONE_JSON"' | if type == "array" then . else error("not a list") end
     | ($names[0] // {}) as $names
     | [.[] | select(type == "object" and (.status == 0 or .status == null))] | .[:30]
     | map((.projectId // "" | tostring) as $p
        | {id: (.id // "" | tostring | .[:64]),
           projectId: ($p | .[:64]),
           title: (.title // "" | tostring | .[:300]),
           project: (($names[$p] // (if $p | startswith("inbox") then "Inbox" else "" end)) | .[:100]),
           acct: $ENV.ACCT})' \
    2>/dev/null >"$work/tasks" || { echo "error"; return 1; }
  (($(stat -c %s "$work/tasks") <= MAX_LIST)) || { echo "error"; return 1; }
  cat "$work/tasks"
}

# post_focus RECORD -> 0 sent (any 2xx), 2 refused for good (400/413/422: the record
# itself is unacceptable), 3 token refused (401/403), 1 everything else, kept and retried
# later: network, timeouts, rate limits, 5xx, and 4xx answers about the endpoint rather
# than the record (404, 405, 410...), so a moved API or a maintenance page can't wipe the
# queue.
post_focus() {
  local out code
  out=$(api POST /focus "$1") || return 1
  code=${out##*$'\n'}
  case $code in
  2??) return 0 ;;
  401 | 403) return 3 ;;
  400 | 413 | 422) return 2 ;;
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

# ---- The queue: one JSON line per unsent record, {"acct", "id", "record", "tried"?}.
#
# Every finished session is appended (and flushed to disk) before anything is sent, then
# the queue is sent oldest first, one record at a time, each removed from the file as soon
# as TickTick has it. A record is only sent while the queue file can be rewritten (checked
# just before each send), so a full or read-only disk stops sending instead of resending.
# A kill, a restart or a full disk loses nothing. Each record is marked "tried" on disk
# just before it's sent; a tried record still in the queue (its answer was lost, or its
# line couldn't be removed afterwards) is only sent again if TickTick's own list of focus
# records doesn't already have one with the same start and end. Sending stops at the
# first failure worth retrying (network, rate limit), so an unreachable TickTick costs one
# try, not one per queued record, and after two records in a row are refused for good.
# A record's id comes from its account and start time, so the same session saved twice
# (two bars logging it) is kept once while it waits.
#
# Two locks: QUEUE.lock (fd 9) guards each read-modify-write of the file and is only held
# for a moment; QUEUE.send (fd 8) lets one helper send at a time, so no record is posted
# twice by two senders. Records, ids and accounts reach jq on stdin or through the
# environment, never as arguments.
QUEUE_MAX=1000
QUEUE_BYTES=$((4 * 1024 * 1024)) # 1,000 records of at most 2 KB fit well inside
RECORD_BYTES=2048
QDIR=$(dirname "$QUEUE")

# The queue is only read or written while it is a regular file of this user's (not a
# link, a pipe or a device) of a sane size, or not there yet.
queue_ok() { plain_or_absent "$QUEUE" "$QUEUE_BYTES"; }

# Flushes the queue folder, so a created, replaced or removed file's entry is on disk too.
sync_dir() { sync "$QDIR" 2>/dev/null; }

# Every wait for the file lock is bounded: a stuck holder makes this helper give up, not hang.
lock_queue() { flock -w 10 9; }

# rewrite_queue COMMAND...: the command reads the queue on stdin; only if it finishes cleanly
# does its output, flushed to disk, replace the queue (and the folder is flushed). Any
# failure leaves the old file as it was: a resend beats a loss.
rewrite_queue() {
  rm -f "$QUEUE.tmp" || return 1   # whatever a leftover is, it's replaced by a fresh file
  if ! "$@" <"$QUEUE" >"$QUEUE.tmp" || ! sync "$QUEUE.tmp"; then rm -f "$QUEUE.tmp"; return 1; fi
  if [[ -s $QUEUE.tmp ]]; then mv -f "$QUEUE.tmp" "$QUEUE" || { rm -f "$QUEUE.tmp"; return 1; }
  else rm -f "$QUEUE.tmp" "$QUEUE" || return 1; fi
  sync_dir
}

# queue_add RECORD ACCOUNT ID: append one line under the file lock; succeeds only once the
# line and the file's entry in its folder are on disk. A failed append (or flush) is cut
# back off, so it can't corrupt the next line and isn't sent after "save-failed".
evicted=0
queue_add() {
  local line size lines rc=0
  line=$(QA=$2 QI=$3 jq -c '{acct: $ENV.QA, id: $ENV.QI, record: .}' <<<"$1") && [[ -n $line ]] || return 1
  lock_queue || return 1
  queue_ok || { flock -u 9; return 1; }
  # Already saved (the same session logged twice): nothing to add.
  if [[ -s $QUEUE ]] && grep -qF "\"id\":\"$3\"" "$QUEUE"; then flock -u 9; return 0; fi
  size=0
  if [[ -e $QUEUE ]]; then size=$(stat -c %s "$QUEUE") && [[ -n $size ]] || { flock -u 9; return 1; }; fi
  # An older version's interrupted write may have left a line without its newline.
  if ((size > 0)) && [[ -n $(tail -c 1 "$QUEUE") ]]; then line=$'\n'$line; fi
  if printf '%s\n' "$line" >>"$QUEUE" && sync "$QUEUE" && [[ $(tail -n 1 "$QUEUE") == "${line#$'\n'}" ]] \
    && sync_dir; then
    # Over the cap the oldest lines go (the record just added is the newest, so it stays);
    # a failed trim leaves the file longer, nothing lost.
    lines=$(wc -l <"$QUEUE")
    if ((lines > QUEUE_MAX)) && rewrite_queue tail -n "$QUEUE_MAX"; then evicted=$((lines - QUEUE_MAX)); fi
  else
    # Cut back to how it was, and make sure the cut is on disk; if not, it's unclear
    # whether the record survives.
    if truncate -s "$size" "$QUEUE" 2>/dev/null && sync "$QUEUE" 2>/dev/null; then rc=1; else rc=2; fi
  fi
  flock -u 9
  return $rc
}

# next_record: under the file lock, pick the oldest line for the current account not already
# handled in this run, then rewrite the queue: tidied (lines from older versions: a bare
# record has no account and can never be sent, so it goes; one with an account but no id
# gets an id) and with that line marked "tried" *before* it is sent. The mark is on disk
# from then on, so if the answer is lost (killed, timed out) or the line can't be removed
# after TickTick took it, even across a reboot, the record is checked against TickTick
# before it's ever sent again. Prints the line as it was before this mark, or nothing. Returns 2 when the queue can't
# be rewritten (then nothing is handed out: it couldn't be marked, nor removed afterwards),
# 1 when the lock couldn't be had.
next_record() {
  local out="" rc=0
  lock_queue || return 1
  queue_ok || { flock -u 9; return 2; }
  if [[ -s $QUEUE ]]; then
    printf '%s\n' $sent_ids $dropped_ids >"$work/skip"
    out=$(jq -cR --rawfile skip "$work/skip" '(reduce ($skip | split("\n"))[] as $x ({}; .[$x] = true)) as $s
        | try fromjson catch null
        | select(type == "object" and .acct == $ENV.ACCT and (.id | type) == "string"
                 and (.record | type) == "object" and ($s[.id] | not))' <"$QUEUE" | head -n 1)
    local cid=""
    [[ -z $out ]] || cid=$(jq -r '.id' <<<"$out")
    if CID=$cid NOW=$(date +%s%N) rewrite_queue jq -cR 'try fromjson catch null
        | select(type == "object" and (.acct | type) == "string" and (.record | type) == "object")
        | if (.id | type) == "string" then . else .id = "old-\(input_line_number)-\($ENV.NOW)" end
        | if .id == $ENV.CID then .tried = true else . end'; then
      :   # out is the line as it was: its "tried" says whether an earlier attempt may have landed
    else
      out="" rc=2
    fi
  fi
  flock -u 9
  printf '%s' "$out"
  return $rc
}

# forget_record ID: under the file lock, remove that line (sent, or refused for good).
# A failure leaves it in the queue, marked "tried", so it's checked before any resend.
forget_record() {
  local rc=0
  lock_queue || return 1
  queue_ok || { flock -u 9; return 1; }
  [[ ! -s $QUEUE ]] || RID=$1 rewrite_queue jq -cR 'try fromjson catch null | select(type == "object" and .id != $ENV.RID)' || rc=1
  flock -u 9
  return $rc
}

# Times in TickTick's and the widget's formats ("2026-12-05T10:33:18+0100",
# "2026-11-30T09:50:24.000+0000") as epoch seconds.
JQ_EPOCH='def epoch: capture("^(?<d>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(\\.[0-9]+)?(?<sg>[+-])(?<h>[0-9]{2}):?(?<m>[0-9]{2})$")
  | (.d + "Z" | fromdateiso8601) - ((.sg + "1" | tonumber) * ((.h | tonumber) * 3600 + (.m | tonumber) * 60));
# strict: the same, but a time in any other format is an error instead of nothing.
def strict: [epoch] | if length == 1 then .[0] else error("not a time") end;'

# already_logged RECORD -> 0 TickTick already has a focus with this start and end, 1 it
# doesn't, 2 couldn't tell (then nothing is sent). "It doesn't" needs a well-formed answer:
# exactly one JSON value, a list, in which every entry is an object with a readable start and end time.
# Anything else (another shape, an entry without valid times, an empty body, several JSON
# values or anything after the list) is "couldn't tell".
already_logged() {
  local q out code
  q=$(jq -r "$JQ_EPOCH"' "from=\(.startTime | epoch - 60 | strftime("%Y-%m-%dT%H:%M:%S%%2B0000"))&to=\(.endTime | epoch + 60 | strftime("%Y-%m-%dT%H:%M:%S%%2B0000"))&type=0"' <<<"$1" 2>/dev/null) \
    && [[ $q =~ ^from=[0-9T:%B-]+\&to=[0-9T:%B-]+\&type=0$ ]] || return 2
  out=$(api GET "/focus?$q") || return 2
  code=${out##*$'\n'}
  [[ $code == 200 ]] || return 2
  sed '$d' <<<"$out" | R="$1" jq -e -s "$JQ_EPOCH"' ($ENV.R | fromjson) as $r
      | ($r.startTime | strict) as $s | ($r.endTime | strict) as $e
      | '"$ONE_JSON"'
      | if type != "array" then error("not a list") else . end
      | map(if type == "object" and (.startTime | type) == "string" and (.endTime | type) == "string"
            then [(.startTime | strict), (.endTime | strict)] else error("not a focus record") end)
      | any(.[]; (.[0] - $s | fabs) <= 1 and (.[1] - $e | fabs) <= 1)' >/dev/null 2>&1
  case $? in 0) return 0 ;; 1) return 1 ;; *) return 2 ;; esac
}

# send_queue: sends the current account's queued records, oldest first. Sets sent_ids,
# dropped_ids, token_refused, stuck; stops at the first retryable failure, a refused token,
# a queue that can't be rewritten (nothing is sent that couldn't be marked and removed),
# or a TERM/INT/HUP (bash runs the trap once the request in flight has finished, so that
# record's outcome is still written down). A record marked "tried" is only sent again if
# TickTick doesn't already have it. Each id is tried at most once per run.
sent_ids=" " dropped_ids=" " token_refused=0 stuck=0 stop=0
send_queue() {
  local line id record status refused=0 got
  trap 'stop=1' TERM INT HUP
  while ((!stop)); do
    line=$(next_record); got=$?
    ((got == 2)) && stuck=1
    [[ -n $line ]] || break
    id=$(jq -r '.id' <<<"$line")
    record=$(jq -c '.record' <<<"$line")
    status=1
    if [[ $(jq -r '.tried // false' <<<"$line") == true ]]; then
      already_logged "$record"
      case $? in 0) status=0 ;; 1) send_record "$record"; status=$? ;; *) status=1 ;; esac
    else
      send_record "$record"
      status=$?
    fi
    case $status in
    0) refused=0; sent_ids+="$id "; forget_record "$id" || { stuck=1; break; } ;;
    2) dropped_ids+="$id "; forget_record "$id" || { stuck=1; break; }
       # Two refusals in a row look like TickTick changed, not like bad records: keep the rest.
       ((++refused < 2)) || break ;;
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
  [[ $record != "{}" && ${#record} -le $RECORD_BYTES ]] || { echo "bad-record"; exit 1; }
  # A session with no account (started before the token was set, its account never
  # confirmed, or from an older version) is never sent: there's no telling whose time it is.
  [[ $owner =~ ^[0-9a-f]{16}$ ]] || { echo "no-account"; exit 1; }
  if [[ ! -d $QDIR ]]; then
    mkdir -p "$QDIR" && sync "$(dirname "$QDIR")" 2>/dev/null || { echo "save-failed"; exit 1; }
  fi
  # The lock files are opened only as plain files of this user's (a pipe would block here).
  plain_or_absent "$QUEUE.lock" 0 && plain_or_absent "$QUEUE.send" 0 || { echo "save-failed"; exit 1; }
  exec 9>>"$QUEUE.lock" 8>>"$QUEUE.send" || { echo "save-failed"; exit 1; }
  # The same session (account and start) always gets the same id, so saving it twice keeps one.
  start=$(jq -r '.startTime // "" | tostring' <<<"$record")
  if [[ -n $start ]]; then id=$(printf '%s %s' "$owner" "$start" | sha256sum | cut -c1-16)
  else id=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n'); fi
  # Saved before anything else: from here on, nothing short of losing the disk loses it.
  queue_add "$record" "$owner" "$id"
  case $? in 0) ;; 2) echo "save-unsure"; exit 1 ;; *) echo "save-failed"; exit 1 ;; esac
  ev=""; ((evicted > 0)) && ev=" evicted:$evicted"
  # No usable token right now: kept, sent once there is one.
  [[ -n $acct ]] || { echo "no-token$ev"; exit 1; }
  # Started under another token: kept for that account, sent only once it's back.
  [[ $owner == "$acct" ]] || { echo "other-account$ev"; exit 1; }
  # Another helper is still sending (one left over from a restart, or the previous
  # session's): it takes this record too, or the next session does.
  flock -w 20 8 || { echo "saved$ev"; exit 0; }
  send_queue
  others=0
  for d in $dropped_ids; do [[ $d == "$id" ]] || others=$((others + 1)); done
  extra=$ev; ((others > 0)) && extra+=" dropped:$others"
  ((stuck)) && extra+=" stuck"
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
  [[ ${out##*$'\n'} =~ ^2[0-9][0-9]$ ]] || { echo "error"; exit 1; }
  echo "ok"
  ;;
*)
  echo "usage: ticktick.sh present|account|search|upcoming|focus|complete  (request as one JSON line on stdin)" >&2
  exit 1
  ;;
esac
