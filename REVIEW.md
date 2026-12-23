# Review checklist

Run through this before every push. Each item is a mistake this plugin has already
shipped once and had to fix (versions 1.4.1 to 1.5.0). When one item turns up a
problem, look for the same problem in every other place of the same kind in the same
release: every other file read, every other `jq` call, every other process.

## Files that are read

- Is the file checked before it is read: a regular file (not a pipe, a device or a
  directory), owned by the user, within a size limit? Is the check made on the open
  file, and is the read capped and timed?
- Does a secret file (the token) also have to be closed to group and others?
- Does the shell (QML) ever read a file directly? It shouldn't: `FileView` only
  watches and writes (`preload: false`), reading goes through `SafeFile` or the helper.
- Are files that are opened for writing or locking (`>>`, `exec 9>>`) checked too?
  A pipe in their place blocks the open.

## Input and responses

- Does every JSON text have to be exactly one JSON value (`jq -s` with `ONE_JSON`)?
- Is the expected shape required (a list, objects, string fields that parse), with
  anything else treated as an error and not as an empty or negative answer?
- Is every size bounded: the response, a request line, one record, each field handed
  to the widget, the list as a whole?
- Does only a clearly permanent answer (400, 413, 422) drop data? Timeouts, 5xx, 429
  and other 4xx keep it.

## "Not sure" is never "no"

- When a lookup, a write or a removal fails or gives an unclear answer, does the code
  take the safe side (keep the record, send nothing) and say so?
- Is "saved" only reported after the write and its folder entry are flushed to disk?
- Is nothing sent that couldn't first be marked on disk as tried?

## State that has to last

- Does anything needed after a reboot live in `XDG_RUNTIME_DIR` or in memory? It has
  to be in the state folder, flushed.
- Can a restart, a kill or a second bar replay something that was already done (a
  request file, a finished focus, a queued record)?
- Is every wait bounded (locks, network, child processes)?

## Several bars, quick clicks and sudden exits

- Can an older snapshot of the state file, read back late, undo a newer change? Every
  save raises `rev`, and lower ones are ignored.
- Does an automatic save (a lookup answering) write this copy's state over a change made
  on another bar a moment before?
- What happens if the panel is destroyed or the shell killed right after this line? A
  child process that has to finish must not be a direct child of the shell; one that has
  to stop (mpv, its `yt-dlp`, `pw-record`) needs `PR_SET_PDEATHSIG`.
- Is something started while its previous run is still ending, and does it then start?
- Is anything remembered by a number the system reuses (PipeWire ids, pids)?

## Work done all the time

- Does an animation or `Behavior` follow a value that a timer changes? It then never
  stops, and the shell redraws at 60 frames a second, also with the panel closed.
- Does every poll slow down when there is nothing to find?

## Accounts

- Is every session, picked task and queued record bound to the account (token
  fingerprint) it started under, and only ever sent with that token?
- Is the account read from disk at the moment it's needed, never from a value kept in
  memory? What happens if the token changes in the gap?
- Is a session with no confirmed account left unsent rather than guessed?

## Secrets and private data

- Does anything private (token, task titles, ids, records) appear in process
  arguments? It goes through stdin, the environment or a private file.
- Are temporary files in the private folder (never `/tmp`), and cleaned up after a
  killed helper?
- Does `curl` run with `-q`, a config file for the URL and token, and no redirects?
- Is anything handed to another program (mpv, a browser) limited to what's expected
  (http(s) links, built-in sounds)?

## Before pushing

- `bash -n ticktick.sh`, and no apostrophes inside single-quoted `jq` programs.
- Run the helper against a scratch `HOME` with bad inputs: missing, empty, mode 644,
  oversized, a pipe, a link to `/dev/zero`, two JSON values, trailing text.
- In the live shell: start, restart the shell, pause, skip, reset. The state must
  follow and nothing may be logged twice.
- README and the storage table match what the code does.
