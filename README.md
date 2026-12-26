# Omarchy Pomodoro

A pomodoro timer for the [Omarchy](https://omarchy.org) bar, with YouTube live
streams or ambient sounds as focus music, and optional logging of every
session to TickTick.

![The pomodoro panel](preview.png)

## Features

- **Bar countdown**: a timer icon next to the clock that turns into the time
  left while a session runs (a cup during breaks, dimmed while paused).
- **Compact panel**: the countdown and start / pause / +5 min / break / reset stay on
  top (**Break** ends a focus early, and reads **Focus** during a break); **Task**, **Today**, **Length** and **Music** are sections that open one at a time
  and show what's set while closed. Settings are behind the gear, and the panel
  scrolls if it ever outgrows the screen.
- **Focus music**:
  - any YouTube link, live stream or video (videos loop), played through
    `mpv` and `yt-dlp` with no browser and no ads;
  - built-in ambient sounds that work offline: rain, rain on a roof, white
    noise and brown noise;
  - shows a loading indicator in the **Music** row and meter while a stream
    connects or reconnects.
- **Audio meter**: a Winamp-style spectrum of the music while the panel is
  open, which you can turn off in the settings. It listens to the plugin's own
  player only, never the microphone.
- **Long breaks**: every fourth session ends in a 20-minute break. Dots at the
  top show where you are; both numbers are under **Length**, and "Never" turns
  long breaks off.
- **Five more minutes**: **+5 min** adds time to the focus or break that's on,
  and the panel always says when it ends.
- **Today**: sessions and time focused today, with an optional daily goal. It
  stays when you reset the timer. A focus of less than a minute doesn't count.
- **Breaks**: configurable break length, optional auto-start of the next
  focus, and music that stops during breaks and reconnects to the live edge
  of the stream when focus resumes.
- **Gentle chime** and a notification whenever a focus or break ends.
- **TickTick** (optional): pick the task you're working on, and each finished
  focus is logged to TickTick as a pomodoro on that task. TickTick's own timer
  never runs.
- **Survives restarts**: a running timer carries on through a shell restart
  or a re-login.

## Requirements

Omarchy with the Quickshell-based `omarchy-shell`, plus `mpv`, `yt-dlp`,
`jq`, `curl`, `python3`, `stdbuf` (coreutils), `setpriv` (util-linux) and PipeWire's
`pw-play`, `pw-record` and `pw-link`. All of them ship with Omarchy or are available in the Arch repositories.

## Install

```bash
omarchy plugin add https://github.com/alessandrobelli/omarchy-pomodoro.git
omarchy plugin enable alessandrobelli.pomodoro --section center
```

Plugins run as unsandboxed code inside the shell, so `omarchy plugin add`
installs it disabled until you enable it. Read the code first if you like:
it's two QML files, two small shell scripts, a tiny mpv Lua script and the meter's Python script.

Update later with `omarchy plugin update alessandrobelli.pomodoro`.

## Remove

```bash
omarchy plugin remove alessandrobelli.pomodoro
```

This disables the plugin and deletes its folder. It leaves your timer state and any
unsent TickTick sessions in `~/.local/state/omarchy/`, and your TickTick token
in `~/.config/omarchy/ticktick-token`. Delete them yourself if you no longer
need them:

```bash
rm -f ~/.local/state/omarchy/pomodoro.json ~/.local/state/omarchy/pomodoro-ticktick-queue.jsonl*
rm -f ~/.config/omarchy/ticktick-token
rm -rf "${XDG_RUNTIME_DIR:-$HOME/.local/state/omarchy}"/{alessandrobelli-pomodoro,pomodoro-ticktick.*}
```

## Use

| Where | Action |
|---|---|
| Bar icon, left click | Open or close the panel |
| Bar icon, right click | Start or pause without opening the panel |
| Bar icon, scroll | Change the music's volume while it plays |
| Bar icon, hover | See when it ends and the current task |
| Panel, `Space` | Start or pause |
| Panel, `Esc` | Back from settings, or close |

Pick the music in the panel's **Music** section. Add your own YouTube links
under **Channels** in the settings (the gear).

Scriptable through the shell's IPC, for example from a Hyprland keybinding:

```bash
omarchy-shell alessandrobelli.pomodoro startOrPause   # also: open, toggle, skip, extend, reset, pickTask, doneNext, switchTask, restartMusic
```

## TickTick logging

1. In the [TickTick web app](https://ticktick.com/webapp/), open your avatar →
   **Settings** → **Account** → **API Token** and create a token.
2. Save it, and only it, in `~/.config/omarchy/ticktick-token`, readable only
   by you:

   ```bash
   install -m 600 /dev/null ~/.config/omarchy/ticktick-token
   nano ~/.config/omarchy/ticktick-token
   ```

   The widget only uses the token if the file is a regular file of yours (a
   link to one is fine), closed to group and others (mode 600 or 400) and at
   most 4 KB. Anything else counts as no token.

3. A **Task** section appears under the timer. Pick a task from what's
   due in the next two weeks, or search all of them.

When a focus ends, or is skipped after at least a minute, it's sent to TickTick
through the official Open API (`POST /open/v1/focus`) with its start and end,
the time actually focused, the paused time, and the task. Each finished session
is first saved to a queue in `~/.local/state/omarchy/` (it only counts as saved
once the file and its folder are on disk), even while the token file is missing
or being rewritten. Then the queue is sent oldest first, each session removed as
soon as TickTick has it, so a restart or a dropped connection loses nothing.
Each session is marked as tried in the queue file just before it's sent. If its
answer never arrives (the helper is killed, the request times out after
TickTick took it) or it can't be removed afterwards, the mark stays on disk,
across reboots too, and the session is only sent again if TickTick's list of
focus records doesn't already have one with the same start and end. The same session saved twice (say, by two bars) is kept once.
Sessions are only sent while the queue file can be updated, so a full or
read-only disk pauses sending, with a notification, instead of sending the same
session over and over. If TickTick can't be reached, refuses the token, or
answers about the endpoint rather than the session (404, 5xx, rate limits),
sending stops, nothing is dropped, and the rest goes with the next session. A
session TickTick refuses outright (400, 413, 422) is tried once more without
its task (say, a deleted one); if it's refused again it's dropped with a
notification. Two refused in a row stop the run, so a change on TickTick's side
can't empty the queue in one go. A focus that ends while the shell is closed,
or the laptop is asleep, is logged up to its planned end.
**Reset** abandons a session without logging it.

Finished the task before the timer? **Done, next** logs the focus so far
to it, marks it done in TickTick and opens the picker, while the countdown
keeps running; the rest of the session counts towards the next task you pick.
**Switch** does the same without marking anything done, for when you
move on from a task you haven't finished. Turn logging off
with **Log sessions to TickTick** in the settings.

The token never leaves your machine except to `api.ticktick.com`. It reaches
`curl` through a config file readable only by you in a private folder under
`$XDG_RUNTIME_DIR` (or `~/.local/state/omarchy` when that isn't set, never the
shared `/tmp`), deleted when the request is done, never as a command-line
argument. TickTick replies larger than 4 MB are refused rather than read.
Every focus session, picked task and unsent session is tied to the TickTick
account it started under (a short fingerprint of the token, never the token
itself), kept across restarts. It is only ever sent to, or completed in, that
same account: after switching tokens, a running session is kept for the old
account and sent once its token is back, and a task from the old account needs
picking again. The account is looked up just after a session starts; if the
token file changed after (or right around) that start, the session gets no
account and isn't logged, rather than possibly going to the wrong one. The
fingerprint is of the token, not the TickTick login: a new token for the same
login counts as a new account, so sessions kept for a revoked token stay in the
queue (delete the queue file to drop them). Unsent sessions are capped at the
newest 1,000 (with a notification when older ones are pushed out); ones saved by
older versions without an account can't be attributed and are discarded.
`curl` runs with `-q`, so a `~/.curlrc` can't add tracing or proxies to these
requests.

## Where things are stored

| What | Where |
|---|---|
| Settings, including the picked task (its title, project and ids) and music links | This widget's entry in `~/.config/omarchy/shell.json`; leave it out if you publish your dotfiles |
| Timer state, and today's sessions and time | `~/.local/state/omarchy/pomodoro.json` |
| Owner lock, requests between bars, mpv socket and player status | `$XDG_RUNTIME_DIR/alessandrobelli-pomodoro/` (mode 0700; `~/.local/state/omarchy/alessandrobelli-pomodoro/` without `XDG_RUNTIME_DIR`) |
| TickTick token | `~/.config/omarchy/ticktick-token` |
| Unsent TickTick sessions | `~/.local/state/omarchy/pomodoro-ticktick-queue.jsonl` (plus `.lock` and `.send` lock files) |
| TickTick helper scratch folders (curl config with the token, removed after each request; a leftover from a killed helper, one no running helper holds, is removed on the next run) | `$XDG_RUNTIME_DIR/pomodoro-ticktick.*`, or `~/.local/state/omarchy/pomodoro-ticktick.*` without `XDG_RUNTIME_DIR` |

To remove everything: `omarchy plugin remove alessandrobelli.pomodoro`, then
delete `~/.local/state/omarchy/pomodoro*`, `~/.local/state/omarchy/alessandrobelli-pomodoro/`
(if it exists), `~/.config/omarchy/ticktick-token`, and the widget's entry in
`shell.json`.

## Notes

- **No Google sign-in.** yt-dlp's YouTube login stopped working in 2024, and
  through mpv there are no ads, so YouTube Premium makes no difference here.
- **If the music goes quiet** after a call (Bluetooth headphones switch to a
  call profile and often pause other players), press **Restart music** in the
  panel or run `omarchy-shell alessandrobelli.pomodoro restartMusic`.
- **If music stops working**, YouTube has usually changed something on its
  side; `omarchy update` brings the fixed `yt-dlp`. The timer keeps running
  regardless, and you get a notification.

## Credits

The rain loops are CC0 field recordings from Freesound; see
[`sounds/CREDITS.md`](sounds/CREDITS.md). The chime is generated.

## License

[MIT](LICENSE)
