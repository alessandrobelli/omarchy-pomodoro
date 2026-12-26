import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

Panel {
  id: root
  moduleName: "alessandrobelli.pomodoro"
  ipcTarget: "alessandrobelli.pomodoro"
  manageIpc: false

  property var anchorItem: null
  property var hostWidget: null
  readonly property var barIdentity: hostWidget || root

  function open() {
    setCenterHoverRevealSuppressed(false)
    root.controller.show()
  }

  function openFromHotkey() {
    root.controller.show()
    Qt.callLater(function() {
      if (root.opened) setCenterHoverRevealSuppressed(true)
    })
  }

  function close() {
    setCenterHoverRevealSuppressed(false)
    root.controller.hide()
  }

  function toggle() {
    if (root.opened) root.close()
    else root.openFromHotkey()
  }

  function switchPanel(direction) {
    if (root.bar && typeof root.bar.switchPanelFrom === "function")
      return root.bar.switchPanelFrom(root.barIdentity, direction)
    return false
  }

  function setCenterHoverRevealSuppressed(value) {
    if (root.bar && typeof root.bar.setCenterHoverRevealSuppressed === "function")
      root.bar.setCenterHoverRevealSuppressed(value)
    else if (root.bar && "centerHoverRevealSuppressed" in root.bar)
      root.bar.centerHoverRevealSuppressed = value
  }

  // ---- Settings, stored inline on this widget's shell.json entry.

  readonly property var defaultChannels: [
    { name: "Lofi hip hop", url: "https://www.youtube.com/watch?v=rFZHOHl-L8A" },
    { name: "Lofi house", url: "https://www.youtube.com/watch?v=3PFJ9SETS4M" },
    { name: "Final Fantasy lofi", url: "https://www.youtube.com/watch?v=gEGQciAcSnI" }
  ]

  // Built-in sounds that need no internet: mpv generates the noise itself,
  // the rain loops are CC0 field recordings shipped with the plugin.
  readonly property var ambientSounds: [
    { name: "Rain", icon: "󰖗", url: Qt.resolvedUrl("sounds/rain.oga").toString().replace(/^file:\/\//, "") },
    { name: "Rain on roof", icon: "󰖗", url: Qt.resolvedUrl("sounds/rain-roof.oga").toString().replace(/^file:\/\//, "") },
    { name: "White noise", icon: "󰔊", url: "av://lavfi:anoisesrc=color=white:amplitude=0.06" },
    { name: "Brown noise", icon: "󰔊", url: "av://lavfi:anoisesrc=color=brown:amplitude=0.25" }
  ]

  // Writes land in shell.json asynchronously; keep them here so a second
  // change made before the first round-trips doesn't read stale values.
  property var pendingSettings: ({})

  function pref(name, fallback) {
    if (pendingSettings[name] !== undefined) return pendingSettings[name]
    return setting(name, fallback)
  }

  function saveSettings(patch) {
    var next = {}
    var current = root.settings || {}
    for (var k in current) next[k] = current[k]
    for (var p in pendingSettings) next[p] = pendingSettings[p]
    for (var q in patch) next[q] = patch[q]
    var pending = {}
    for (var r in pendingSettings) pending[r] = pendingSettings[r]
    for (var s in patch) pending[s] = patch[s]
    pendingSettings = pending
    var written = root.bar && root.bar.shell && typeof root.bar.shell.updateEntryInline === "function"
      && root.bar.shell.updateEntryInline(root.moduleName, next)
    // Nothing changed (e.g. the selected channel clicked again), so no settings
    // update will come back to clear these; left pending they would shadow a
    // change made later on another monitor's bar and get written back over it.
    if (!written) {
      var kept = {}
      for (var t in pendingSettings) if (!(t in patch)) kept[t] = pendingSettings[t]
      pendingSettings = kept
    }
  }

  // Drop pending values once shell.json has caught up with them.
  onSettingsChanged: {
    var pending = {}
    var changed = false
    for (var k in pendingSettings) {
      var saved = root.settings ? root.settings[k] : undefined
      if (JSON.stringify(saved) === JSON.stringify(pendingSettings[k])) changed = true
      else pending[k] = pendingSettings[k]
    }
    if (changed) pendingSettings = pending
  }

  function clampInt(value, low, high, fallback) {
    var n = parseInt(value, 10)
    if (isNaN(n)) return fallback
    return Math.max(low, Math.min(high, n))
  }

  readonly property var channels: {
    var list = pref("channels", null)
    return Array.isArray(list) ? list : defaultChannels
  }
  // "" means no music.
  readonly property string channelUrl: pref("channel", channels.length > 0 ? channels[0].url : "")
  readonly property int focusMinutes: clampInt(pref("focusMinutes", 25), 1, 600, 25)
  readonly property int breakMinutes: clampInt(pref("breakMinutes", 5), 1, 120, 5)
  // Every so many finished sessions the break is a long one; 0 turns that off.
  readonly property int longBreakMinutes: clampInt(pref("longBreakMinutes", 20), 1, 120, 20)
  readonly property int longBreakEvery: clampInt(pref("longBreakEvery", 4), 0, 12, 4)
  readonly property int dailyGoal: clampInt(pref("dailyGoal", 0), 0, 30, 0)   // sessions; 0 is no goal
  readonly property bool stopMusicOnBreak: pref("stopMusicOnBreak", true) === true
  readonly property bool autoContinue: pref("autoContinue", true) === true
  readonly property bool clock24: pref("clock24", true) === true
  readonly property bool chime: pref("chime", true) === true
  readonly property bool ticktickLogging: pref("ticktick", true) === true
  // { id, projectId, title, project, acct } or null; acct is the account it was picked under.
  readonly property var task: pref("task", null)
  readonly property bool showMeter: pref("meter", true) === true
  readonly property int volume: clampInt(pref("volume", 60), 0, 100, 60)
  readonly property var presets: [25, 30, 50]
  readonly property bool customDuration: presets.indexOf(focusMinutes) === -1

  function channelName(url) {
    var all = channels.concat(ambientSounds)
    for (var i = 0; i < all.length; i++)
      if (all[i].url === url) return all[i].name
    return ""
  }

  // ---- Timer state.

  property string phase: "idle"     // idle | focus | break
  property bool running: false
  property double endsAt: 0
  property double remainingMs: 0
  property int sessionsDone: 0
  // How long the phase was set to last when it started, plus any time added since;
  // a length changed in the settings only counts from the next one.
  property double phaseMs: 0
  property bool longBreak: false
  property double switchedMs: 0    // focused in this session before the last task switch
  property int cycleDone: 0        // sessions finished since the last long break
  // What was finished on dayKey. Reset leaves it alone.
  property string dayKey: ""
  property int daySessions: 0
  property double dayMs: 0
  property double nowMs: Date.now()
  // For the TickTick focus record: when this focus began and how long it sat paused.
  property double focusStartedAt: 0
  property double pauseMs: 0
  property double pausedAt: 0
  // Identifies the current phase, so a request from another bar can't skip or
  // log a phase that has already moved on.
  property double phaseId: 0

  readonly property bool paused: phase !== "idle" && !running
  readonly property double phaseTotalMs: phase !== "idle" && phaseMs > 0 ? phaseMs
    : (phase === "break" ? breakMinutes : focusMinutes) * 60000
  readonly property double leftMs: phase === "idle" ? focusMinutes * 60000 : (running ? Math.max(0, endsAt - nowMs) : remainingMs)
  readonly property real progress: phase === "idle" || phaseTotalMs <= 0 ? 0 : Math.min(1, 1 - leftMs / phaseTotalMs)
  readonly property string timeText: formatTime(leftMs)

  readonly property string phaseIcon: phase === "break" ? "󰅶" : (paused ? "󰏤" : "󰔛")
  readonly property string barLabel: scrolledVolume >= 0 ? "󰕾 " + scrolledVolume + "%"
    : phase === "idle" ? "󰔛" : phaseIcon + " " + timeText

  // Buttons don't elide, so long labels are cut to fit the column.
  function fit(text, max) {
    var t = String(text || "")
    return t.length > max ? t.slice(0, max - 1).trim() + "…" : t
  }

  function formatTime(ms) {
    var total = Math.max(0, Math.ceil(ms / 1000))
    var m = Math.floor(total / 60)
    var s = total % 60
    return (m < 10 ? "0" : "") + m + ":" + (s < 10 ? "0" : "") + s
  }

  function beginPhase(next) {
    var minutes = next === "break" ? (longBreak ? longBreakMinutes : breakMinutes) : focusMinutes
    if (next === "focus") {
      focusStartedAt = Date.now()
      pauseMs = 0
      bindFocusAccount()
    }
    phase = next
    phaseId = Date.now()
    // A new phase starts unpaused; a pause left over from a skipped phase
    // would otherwise count as paused time in the next focus record.
    pausedAt = 0
    phaseMs = minutes * 60000
    switchedMs = 0
    remainingMs = phaseMs
    endsAt = Date.now() + remainingMs
    nowMs = Date.now()
    running = true
    saveState()
  }

  function startOrPause() {
    if (phase === "idle") {
      beginPhase("focus")
    } else if (running) {
      remainingMs = Math.max(0, endsAt - Date.now())
      pausedAt = Date.now()
      running = false
      saveState()
    } else {
      if (pausedAt > 0) pauseMs += Date.now() - pausedAt
      pausedAt = 0
      // A focus that started paused (break ended without auto-start) begins now.
      if (phase === "focus" && focusStartedAt === 0) {
        focusStartedAt = Date.now()
        pauseMs = 0
        bindFocusAccount()
      }
      endsAt = Date.now() + remainingMs
      nowMs = Date.now()
      running = true
      saveState()
    }
  }

  function reset() {
    phase = "idle"
    // A new id, so copies can tell this state is newer than the session it ends.
    phaseId = Date.now()
    running = false
    remainingMs = 0
    sessionsDone = 0
    phaseMs = 0
    switchedMs = 0
    longBreak = false
    cycleDone = 0
    focusStartedAt = 0
    focusAccount = ""
    pauseMs = 0
    pausedAt = 0
    saveState()
  }

  // More time for the phase that's on, running or paused.
  function extend() {
    if (phase === "idle") return
    var added = Math.min(5 * 60000, 600 * 60000 - phaseTotalMs)
    if (added <= 0) return
    phaseMs = phaseTotalMs + added
    remainingMs += added
    endsAt += added
    nowMs = Date.now()
    saveState()
  }

  // ---- Today: sessions and time focused, kept with the timer state.

  function dayOf(ms) {
    var d = new Date(ms)
    function pad(n) { return (n < 10 ? "0" : "") + n }
    return d.getFullYear() + "-" + pad(d.getMonth() + 1) + "-" + pad(d.getDate())
  }

  readonly property bool dayIsToday: dayKey !== "" && dayKey === dayOf(nowMs)
  readonly property int todaySessions: dayIsToday ? daySessions : 0
  readonly property double todayMs: dayIsToday ? dayMs : 0

  // Start, paused time and time really focused, up to endMs.
  // s holds focusStartedAt, pauseMs and pausedAt (the live timer or a saved one).
  function focusSpan(endMs, s) {
    var paused = s.pauseMs + (s.pausedAt > 0 ? endMs - s.pausedAt : 0)
    // Sessions from before logging existed have no start; work it back from the clock.
    var start = s.focusStartedAt > 0 ? s.focusStartedAt : endMs - (phaseTotalMs - leftMs) - paused
    return { start: start, paused: paused, active: endMs - start - paused }
  }

  // Counts a finished focus, with the parts before any task switch, towards the day it
  // ended on. As with TickTick, less than a minute is nothing.
  function countFocus(endMs, s) {
    var active = Math.max(0, focusSpan(endMs, s).active) + Math.max(0, s.switchedMs || 0)
    if (active < 60000) return false
    var day = dayOf(endMs)
    if (day !== dayKey) {
      dayKey = day
      daySessions = 0
      dayMs = 0
    }
    dayMs += active
    daySessions += 1
    return true
  }

  // ---- TickTick: log each finished focus as a pomodoro record.

  readonly property string ticktickScript: Qt.resolvedUrl("ticktick.sh").toString().replace(/^file:\/\//, "")
  property bool hasToken: false
  // Each focus session is bound to the account it started under (focusAccount,
  // saved with the timer state), and each picked task to the account it came
  // from, so a token change never sends one account's time or task ids to another.
  //
  // The account is never taken from a value kept in memory, which could still be
  // the previous token's: when a segment starts, the helper is asked for the
  // fingerprint of the token on disk *after* that moment. Until it answers the
  // session is "pending" and can't be sent anywhere; the answer only applies to
  // the segment that asked (a newer start asks again). The helper also says when
  // the token file last changed: if that's after the segment started (or within two
  // seconds of it: file clocks can be coarse), the token on disk now may not be the
  // one the session started under, so the session gets no account at all rather
  // than possibly the wrong one.
  property string focusAccount: ""
  property real accountFor: 0

  function bindFocusAccount() {
    focusAccount = "pending"
    accountFor = focusStartedAt
    // One already running answers for an older segment; it asks again when it exits.
    if (!accountProc.running) accountProc.running = true
  }

  Process {
    id: accountProc
    property real askedFor: 0
    command: [root.ticktickScript, "account"]
    onStarted: askedFor = root.accountFor
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var m = /^([0-9a-f]{16}) ([0-9]{1,16})$/.exec(String(text || "").trim())
        if (accountProc.askedFor !== root.focusStartedAt || root.focusAccount !== "pending") return
        root.focusAccount = m && Number(m[2]) < accountProc.askedFor - 2000 ? m[1] : ""
        root.saveState()
      }
    }
    onExited: {
      if (root.focusAccount === "pending" && askedFor !== root.accountFor)
        Qt.callLater(function() { accountProc.running = true })
    }
  }

  // TickTick wants "yyyy-MM-dd'T'HH:mm:ssZ", e.g. 2026-10-19T17:00:00+0200.
  function ticktickTime(ms) {
    var d = new Date(ms)
    function pad(n) { return (n < 10 ? "0" : "") + n }
    var offset = -d.getTimezoneOffset()
    var sign = offset >= 0 ? "+" : "-"
    offset = Math.abs(offset)
    return d.getFullYear() + "-" + pad(d.getMonth() + 1) + "-" + pad(d.getDate())
      + "T" + pad(d.getHours()) + ":" + pad(d.getMinutes()) + ":" + pad(d.getSeconds())
      + sign + pad(Math.floor(offset / 60)) + pad(offset % 60)
  }

  // t is the task the time counts towards (the current one when left out);
  // s holds focusStartedAt, pauseMs and pausedAt (the live timer when left out).
  function logFocus(endMs, t, s) {
    if (!ticktickLogging) return
    if (t === undefined) t = task
    s = s || root
    var acct = s.focusAccount || ""
    // A session bound to an account is always handed to the helper, which saves it even
    // while the token file is missing or being rewritten. Without a token and without an
    // account, TickTick simply isn't set up.
    if (!hasToken && !/^[0-9a-f]{16}$/.test(acct)) return
    var span = focusSpan(endMs, s)
    // A skip in the first minute isn't worth a record.
    if (span.active < 60000) return
    var record = {
      type: 0,
      startTime: ticktickTime(span.start),
      endTime: ticktickTime(endMs),
      duration: Math.round(span.active / 1000),
      pauseDuration: Math.round(span.paused / 1000)
    }
    // A task from another account isn't attached: its id means nothing there.
    if (t && t.id && t.acct && t.acct === acct) record.taskId = t.id
    // A helper per session, started right away: each saves its record to the queue on
    // disk at once (nothing waits in memory, where a shell restart would lose it), and
    // they take turns sending through the helper's own locks.
    var p = logProcComponent.createObject(root, { request: JSON.stringify({ acct: acct, record: record }) })
    if (p) p.running = true
    else notify("󰀦", "Session lost", "The TickTick helper couldn't be started.")
  }

  // A focus that ran out while the shell was down, logged once this copy is
  // the owner and the token has loaded.
  property var expiredFocus: null

  function logExpiredFocus() {
    if (!expiredFocus || !isOwner) return
    // Not set up (yet): wait for the token file to load.
    if (!hasToken && !/^[0-9a-f]{16}$/.test(expiredFocus.focusAccount || "")) return
    var f = expiredFocus
    expiredFocus = null
    logFocus(f.endsAt, task, f)
    // Replace the expired state on disk, so the next restart doesn't log it again.
    if (phase === "idle") saveState()
  }

  onIsOwnerChanged: { logExpiredFocus(); adoptPendingAccount(); Qt.callLater(writeMusicState) }
  onHasTokenChanged: logExpiredFocus()

  // Requests go to ticktick.sh as one JSON line on stdin, never as arguments,
  // so task ids, search text and focus records stay out of the process list.
  Component {
    id: logProcComponent
    Process {
      id: proc
      property string request: ""
      property bool answered: false
      property bool ended: false
      // Run one step away from the shell: a panel that goes away (monitor unplugged,
      // shell restarted) kills only the wrapper, and the helper still saves the session.
      command: ["sh", "-c", '"$0" focus <&0 & wait', root.ticktickScript]
      stdinEnabled: true
      onStarted: {
        write(request + "\n")
        request = ""
      }
      stdout: StdioCollector {
        waitForEnd: true
        onStreamFinished: {
          root.focusLogResult(text)
          proc.answered = true
          if (proc.ended) proc.destroy()
        }
      }
      onExited: {
        ended = true
        if (answered) destroy()
      }
    }
  }

  function focusLogResult(text) {
    var words = String(text || "").trim().split(" ")
    var result = words[0]
    var dropped = 0, evicted = 0
    for (var i = 1; i < words.length; i++) {
      var m = /^(dropped|evicted):(\d+)$/.exec(words[i])
      if (m && m[1] === "dropped") dropped = parseInt(m[2])
      if (m && m[1] === "evicted") evicted = parseInt(m[2])
    }
    var stuck = words.indexOf("stuck") > 0
    if (stuck)
      root.notify("󰀦", "TickTick sending paused", "The queue file can't be updated (disk full?), so nothing more is sent until it can. Saved sessions stay saved.")
    if (dropped > 0)
      root.notify("󰀦", "TickTick refused older sessions",
        dropped + (dropped === 1 ? " saved session was" : " saved sessions were") + " refused for good and dropped.")
    if (evicted > 0)
      root.notify("󰀦", "Oldest unsent sessions dropped",
        "The queue holds at most 1,000 unsent sessions; the oldest " + (evicted === 1 ? "one was" : evicted + " were") + " dropped.")
    if (result === "save-failed")
      root.notify("󰀦", "Session lost", "It couldn't be saved for sending (disk full?), so it won't be logged.")
    else if (result === "save-unsure")
      root.notify("󰀦", "Session may be lost", "Saving it failed and couldn't be cleanly undone (disk full?): it may or may not be logged later.")
    else if (result === "other-account")
      root.notify("󰔟", "Session kept for its account", "It started under another TickTick token and will be sent once that token is back.")
    else if (result === "no-token")
      root.notify("󰔟", "Session kept", "There's no usable token in ~/.config/omarchy/ticktick-token right now (it must be a file of yours with mode 600); it's sent once there is.")
    else if (result === "no-account")
      root.notify("󰀦", "Session not logged", "It has no TickTick account attached (no token when it started, the token changed around its start, or its account couldn't be confirmed), so it isn't sent anywhere.")
    else if (result === "queued" && !stuck)
      root.notify("󰔟", "TickTick unreachable", "The session is saved and will be sent with the next one.")
    else if (result === "auth")
      root.notify("󰀦", "TickTick refused the token", "Sessions are kept and sent once ~/.config/omarchy/ticktick-token works again.")
    else if (result === "rejected")
      root.notify("󰀦", "TickTick rejected the session", "It was refused even without its task, so it wasn't logged.")
    else if (result !== "ok" && result !== "saved" && result !== "queued")
      root.notify("󰀦", "TickTick logging failed", "Check the token in ~/.config/omarchy/ticktick-token.")
  }


  // Whether a usable token is there. The shell only watches the file for changes and
  // never reads it: the helper checks it (a private regular file of this user's, small)
  // and answers yes or no.
  FileView {
    path: Quickshell.env("HOME") + "/.config/omarchy/ticktick-token"
    preload: false
    watchChanges: true
    printErrors: false
    onFileChanged: tokenProc.check()
  }

  Process {
    id: tokenProc
    property bool again: false
    function check() { if (running) again = true; else running = true }
    command: [root.ticktickScript, "present"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.hasToken = String(text || "").trim() === "yes"
    }
    onExited: if (again) { again = false; Qt.callLater(function() { tokenProc.running = true }) }
    Component.onCompleted: check()
  }

  // ---- TickTick task picker.

  property bool pickerOpen: false
  property var taskResults: []
  property string taskStatus: ""   // "", "loading", "empty", "error"
  property string taskQuery: ""

  function openPicker() {
    view = "main"
    openSection = "task"
    pickerOpen = true
    taskQuery = ""
    loadTasks()
    Qt.callLater(function() { taskSearchField.forceActiveFocus() })
  }

  // Set while an outdated search is being stopped: its results are dropped and
  // the current query runs once it has exited.
  property bool taskReloadPending: false

  function loadTasks() {
    taskStatus = "loading"
    // The reload already queued will read the latest query.
    if (taskReloadPending) return
    if (taskProc.running) {
      taskReloadPending = true
      taskProc.running = false
      return
    }
    var q = taskQuery.trim()
    taskProc.request = q === "" ? "{}" : JSON.stringify({ keywords: q })
    taskProc.command = [ticktickScript, q === "" ? "upcoming" : "search"]
    taskProc.running = true
  }

  function chooseTask(t) {
    saveSettings({ task: t ? { id: t.id, projectId: t.projectId, title: t.title, project: t.project || "", acct: t.acct || "" } : null })
    pickerOpen = false
    keyCatcher.forceActiveFocus()
  }

  // Switch task mid-focus: log the focus so far to the current task, optionally
  // complete it in TickTick, and let the countdown carry on for whatever gets
  // picked next. The picker opens on this bar; the logging happens on the owner.
  function switchTask(complete) {
    var t = task
    if (!t || !t.id) return
    if (isOwner) applySwitch(t, complete, phaseId)
    else sendRequest({ action: "switch", task: t, complete: complete, phaseId: phaseId })
    saveSettings({ task: null })
    openPicker()
  }

  function applySwitch(t, complete, forPhase) {
    if (phase === "focus" && focusStartedAt > 0 && forPhase === phaseId) {
      var now = Date.now()
      logFocus(now, t)
      switchedMs += Math.max(0, focusSpan(now, root).active)
      focusStartedAt = now
      pauseMs = 0
      bindFocusAccount()
      if (!running && pausedAt > 0) pausedAt = now
      saveState()
    }
    if (complete) {
      completions.push(JSON.stringify({ projectId: t.projectId, taskId: t.id, acct: t.acct || "" }))
      sendNextCompletion()
    }
  }

  // Completions wait their turn, so a second one sent while the first is
  // still running isn't lost.
  property var completions: []

  function sendNextCompletion() {
    if (completeProc.running || completions.length === 0) return
    completeProc.request = completions.shift()
    completeProc.command = [ticktickScript, "complete"]
    completeProc.running = true
  }

  Process {
    id: completeProc
    property string request: ""
    stdinEnabled: true
    onStarted: {
      write(request + "\n")
      request = ""
    }
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        // Notifications are sent with command-line arguments, so they name no task.
        var result = String(text || "").trim()
        if (result === "ok")
          root.notify("󰄬", "Task done", "Marked done in TickTick.")
        else if (result === "other-account")
          root.notify("󰀦", "Task not completed", "It was picked under another TickTick token; pick it again.")
        else
          root.notify("󰀦", "Couldn't complete task", "Mark it done in TickTick instead.")
      }
    }
    onExited: Qt.callLater(root.sendNextCompletion)
  }

  Process {
    id: taskProc
    property string request: ""
    stdinEnabled: true
    onStarted: {
      write(request + "\n")
      request = ""
    }
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (root.taskReloadPending) return
        var raw = String(text || "").trim()
        // The helper caps every field and the whole list (96 KB) before printing it.
        if (raw.length > 98304) {
          root.taskResults = []
          root.taskStatus = "error"
          return
        }
        try {
          var list = JSON.parse(raw)
          root.taskResults = Array.isArray(list) ? list : []
          root.taskStatus = root.taskResults.length > 0 ? "" : "empty"
        } catch (e) {
          root.taskResults = []
          root.taskStatus = "error"
        }
      }
    }
    onExited: {
      if (!root.taskReloadPending) return
      root.taskReloadPending = false
      Qt.callLater(root.loadTasks)
    }
  }

  Timer {
    id: searchDebounce
    interval: 400
    onTriggered: root.loadTasks()
  }

  function skip() {
    if (phase === "idle") return
    if (isOwner) finishPhase()
    else sendRequest({ action: "skip", phaseId: phaseId })
  }

  function finishPhase() {
    if (phase === "focus") {
      // After a suspend the timer fires late; count the focus up to its planned
      // end, not the hours the laptop was asleep.
      var end = running ? Math.min(Date.now(), endsAt) : Date.now()
      logFocus(end)
      var goalBefore = dayKey === dayOf(end) ? daySessions : 0
      var counted = countFocus(end, root)
      if (counted) cycleDone += 1
      sessionsDone += 1
      longBreak = counted && longBreakEvery > 0 && cycleDone >= longBreakEvery
      var reached = dailyGoal > 0 && goalBefore < dailyGoal && counted && daySessions >= dailyGoal
      notify("󰅶", reached ? "Daily goal reached" : "Focus done",
        longBreak ? "Take a long break: " + longBreakMinutes + " minutes." : "Take a " + breakMinutes + " minute break.")
      beginPhase("break")
    } else if (phase === "break") {
      if (longBreak) cycleDone = 0
      longBreak = false
      if (autoContinue) {
        notify("󰔛", "Break over", "Back to focus for " + focusMinutes + " minutes.")
        beginPhase("focus")
      } else {
        notify("󰔛", "Break over", "Start the next focus session when you're ready.")
        phase = "focus"
        phaseId = Date.now()
        running = false
        phaseMs = focusMinutes * 60000
        switchedMs = 0
        remainingMs = phaseMs
        focusStartedAt = 0
        focusAccount = ""
        pauseMs = 0
        pausedAt = 0
        saveState()
      }
    }
  }

  // The plugin bar API has run() but no shellQuote().
  function shellQuote(value) {
    return "'" + String(value).replace(/'/g, "'\\''") + "'"
  }

  readonly property string chimePath: Qt.resolvedUrl("chime.oga").toString().replace(/^file:\/\//, "")

  function notify(glyph, title, body) {
    if (!root.bar) return
    root.bar.run("omarchy-notification-send -g " + shellQuote(glyph) + " "
      + shellQuote(title) + " " + shellQuote(body))
    if (root.chime) root.bar.run("pw-play --volume 0.7 " + shellQuote(root.chimePath))
  }

  Timer {
    interval: 250
    repeat: true
    running: root.running
    onTriggered: {
      root.nowMs = Date.now()
      // The other bars pick up the next phase from the state file.
      if (root.endsAt - root.nowMs <= 0 && root.isOwner) root.finishPhase()
    }
  }

  // ---- One owner per shell. Every monitor's bar loads its own copy of this
  // panel; only the copy holding this lock plays music, ends phases on its own
  // and answers IPC, so no stream, log or chime happens twice.

  property bool isOwner: false
  // The lock, the request file and mpv's socket live in a private folder:
  // inside XDG_RUNTIME_DIR, or under the user's state folder when that isn't
  // set, never in the shared /tmp. The folder is made 0700 and checked (a real
  // folder, owned by this user, mode 0700) before anything uses it; if the
  // check fails, no copy becomes the owner and requests are ignored.
  readonly property string runtimeBase: Quickshell.env("XDG_RUNTIME_DIR")
    || (Quickshell.env("HOME") + "/.local/state/omarchy")
  readonly property string runtimeDir: runtimeBase + "/alessandrobelli-pomodoro"
  property bool runtimeReady: false
  onRuntimeReadyChanged: writeMusicState()
  property bool runtimeUnsafe: false
  readonly property string runtimeSetup: 'd=$1\n'
    + 'mkdir -p "$(dirname "$d")" && mkdir -p -m 700 "$d" 2>/dev/null\n'
    + 'if [ -d "$d" ] && [ ! -L "$d" ] && [ -O "$d" ] && chmod 700 "$d"; then\n'
    + '  echo ready\n'
    + '  exec flock -o "$d/owner.lock" sh -c "echo owner; exec cat >/dev/null"\n'
    + 'fi\n'
    + 'echo unsafe\n'
    + 'exit 1\n'

  Process {
    id: ownerLock
    running: true
    stdinEnabled: true
    // Waits for the lock, says so, then holds it until this panel goes away
    // (cat ends when the shell closes its stdin).
    command: ["sh", "-c", root.runtimeSetup, "sh", root.runtimeDir]
    stdout: SplitParser {
      onRead: function(line) {
        var l = String(line).trim()
        if (l === "ready") root.runtimeReady = true
        else if (l === "owner") root.isOwner = true
        else if (l === "unsafe") {
          // Retrying can't fix it; stay passive until the shell restarts.
          root.runtimeUnsafe = true
          console.warn("pomodoro: " + root.runtimeDir + " is not a private folder; staying passive")
        }
      }
    }
    onExited: {
      root.isOwner = false
      if (!root.runtimeUnsafe) ownerRetry.restart()
    }
  }

  Timer {
    id: ownerRetry
    interval: 2000
    onTriggered: ownerLock.running = true
  }

  // ---- Small files of the widget's own (the timer state, the request file) are never
  // read by the shell directly. A file view only watches for changes and writes; reading
  // goes through a short script that hands the content over only if the file is a regular
  // file of this user's, no bigger than maxBytes, checked on the open file, and that is
  // timed, so a pipe, a device or a huge file in its place can't stall or fill the shell.
  readonly property string safeRead: '[ -f "$1" ] && [ -O "$1" ] || exit 1\n'
    + 'exec 3<"$1" || exit 1\n'
    + 'set -- $(stat -Lc "%f %u %s" /proc/self/fd/3) "$2"\n'
    + '[ $# -eq 4 ] && [ $(( 0x$1 & 0170000 )) -eq $(( 0100000 )) ] && [ "$2" = "$(id -u)" ] && [ "$3" -le "$4" ] || exit 1\n'
    + 'exec head -c "$4" <&3\n'

  component SafeFile: Scope {
    id: safe
    property string path: ""
    property int maxBytes: 65536
    property bool watch: true
    property bool ready: false
    property bool again: false
    signal loaded(string text)
    signal loadFailed()
    function setText(text) { view.setText(text) }
    function reload() {
      if (path === "" || !watch) return
      if (reader.running) again = true
      else reader.running = true
    }
    onPathChanged: if (ready && watch) reload()
    onWatchChanged: if (ready && watch) reload()
    Component.onCompleted: { ready = true; if (watch) reload() }

    FileView {
      id: view
      path: safe.path
      preload: false
      watchChanges: safe.watch
      printErrors: false
      onFileChanged: safe.reload()
    }

    Process {
      id: reader
      command: ["timeout", "5", "sh", "-c", root.safeRead, "sh", safe.path, String(safe.maxBytes)]
      stdout: StdioCollector {
        waitForEnd: true
        onStreamFinished: {
          var t = String(text || "")
          if (t.length > 0 && t.length <= safe.maxBytes) safe.loaded(t)
          else safe.loadFailed()
        }
      }
      onExited: if (safe.again) { safe.again = false; Qt.callLater(safe.reload) }
    }
  }

  // ---- Persist the timer across shell restarts and share it between the bars:
  // every copy follows the state file, so a pause on one bar shows on all.

  property bool stateRestored: false
  property string lastStateText: ""
  // Goes up with every save, so a copy can tell an older snapshot from a newer one.
  property double rev: 0

  function saveState() {
    rev = Math.max(rev + 1, Date.now())
    lastStateText = JSON.stringify({
      phase: phase,
      phaseId: phaseId,
      rev: rev,
      running: running,
      endsAt: endsAt,
      remainingMs: remainingMs,
      sessionsDone: sessionsDone,
      phaseMs: phaseMs,
      switchedMs: switchedMs,
      longBreak: longBreak,
      cycleDone: cycleDone,
      day: { date: dayKey, sessions: daySessions, ms: dayMs },
      focusStartedAt: focusStartedAt,
      focusAccount: focusAccount,
      pauseMs: pauseMs,
      pausedAt: pausedAt
    }) + "\n"
    stateFile.setText(lastStateText)
  }

  // A lookup started on a bar that went away (monitor unplugged) never answers; the
  // owner asks again, still only for this segment. It first gives the other bar time to
  // answer: asking at once would save this copy's state over a pause made there meanwhile.
  function adoptPendingAccount() {
    if (isOwner && focusAccount === "pending" && !adoptTimer.running) adoptTimer.start()
  }

  Timer {
    id: adoptTimer
    interval: 3000
    onTriggered: {
      if (!root.isOwner || root.focusAccount !== "pending") return
      // A lookup still running answers for an older segment and asks again when it exits.
      root.accountFor = root.focusStartedAt
      if (!accountProc.running) accountProc.running = true
    }
  }

  // A session restored after a restart keeps its account; one whose lookup never
  // finished has none (it's not sent rather than guessed).
  function restoredAccount(saved) {
    var a = String(saved.focusAccount || "")
    return /^[0-9a-f]{16}$/.test(a) ? a : ""
  }

  function finiteNonNeg(value, max) {
    var n = Number(value)
    if (!Number.isFinite(n) || n < 0) return 0
    return max !== undefined ? Math.min(max, n) : n
  }

  function restoreState(raw) {
    var first = !stateRestored
    stateRestored = true
    // Our own write coming back.
    if (raw === lastStateText) return
    var saved
    try { saved = JSON.parse(raw) } catch (e) { return }
    if (!saved) return
    // A snapshot older than the phase this copy is in (a copy that hadn't seen the
    // phase end yet pausing or resuming it) is ignored, so a finished focus can't come
    // back and be logged twice; the owner writes its own state back over it.
    if (!first && (saved.phaseId || 0) < phaseId) {
      if (isOwner) saveState()
      return
    }
    // Two quick saves: the first one can still be read back after the second was made.
    // Applying it would undo the second here while the file says otherwise.
    var savedRev = finiteNonNeg(saved.rev, Number.MAX_SAFE_INTEGER)
    if (!first && savedRev < rev) return
    rev = Math.max(rev, savedRev)
    // Another copy has written newer state, so it dealt with the expired focus.
    if (!first) expiredFocus = null
    var day = saved.day
    if (day && typeof day === "object" && typeof day.date === "string" && /^\d{4}-\d\d-\d\d$/.test(day.date)) {
      dayKey = day.date
      daySessions = Math.floor(finiteNonNeg(day.sessions, 10000))
      dayMs = finiteNonNeg(day.ms, 86400000)
    }
    var active = saved.phase === "focus" || saved.phase === "break"
    if (first && !active) return
    sessionsDone = saved.sessionsDone || 0
    // A phase that ended while the shell was down isn't resumed, but a focus
    // still gets logged up to its planned end.
    if (first && saved.running && saved.endsAt <= Date.now()) {
      if (saved.phase === "focus" && saved.focusStartedAt > 0) {
        expiredFocus = { endsAt: saved.endsAt, focusStartedAt: saved.focusStartedAt,
          focusAccount: restoredAccount(saved), pauseMs: saved.pauseMs || 0, pausedAt: 0,
          switchedMs: finiteNonNeg(saved.switchedMs, 600 * 60000) }
        // Added to the day as it was saved, before this focus ended. Until this copy (or
        // another) saves, a restart starts from that same day again, so it counts once.
        countFocus(saved.endsAt, expiredFocus)
        logExpiredFocus()
      }
      return
    }
    phaseId = saved.phaseId || 0
    phaseMs = finiteNonNeg(saved.phaseMs, 600 * 60000)
    switchedMs = finiteNonNeg(saved.switchedMs, 600 * 60000)
    longBreak = saved.longBreak === true && saved.phase === "break"
    cycleDone = Math.floor(finiteNonNeg(saved.cycleDone, 100))
    // Another copy's pending lookup is still running there; after a restart it isn't.
    // A late snapshot saying "pending" never replaces an account already confirmed for
    // the same segment.
    var incoming = first ? restoredAccount(saved) : String(saved.focusAccount || "")
    var sameSegment = (saved.focusStartedAt || 0) === focusStartedAt
    if (!(incoming === "pending" && sameSegment && /^[0-9a-f]{16}$/.test(focusAccount)))
      focusAccount = incoming
    focusStartedAt = saved.focusStartedAt || 0
    adoptPendingAccount()
    pauseMs = saved.pauseMs || 0
    // Older versions could leave a stale pause behind on a running timer.
    pausedAt = saved.running ? 0 : (saved.pausedAt || 0)
    if (active && saved.running) {
      phase = saved.phase
      endsAt = saved.endsAt
      remainingMs = Math.max(0, saved.endsAt - Date.now())
      nowMs = Date.now()
      running = true
    } else {
      phase = active ? saved.phase : "idle"
      remainingMs = saved.remainingMs || 0
      running = false
    }
  }

  SafeFile {
    id: stateFile
    path: Quickshell.env("HOME") + "/.local/state/omarchy/pomodoro.json"
    onLoaded: function(text) { root.restoreState(text) }
    onLoadFailed: root.stateRestored = true
  }

  // ---- Requests to the owner. A copy that isn't the owner asks for a skip,
  // a task switch or fresh music through this file instead of acting itself,
  // so a phase is never finished or logged by two copies at once.

  property string lastRequestId: ""
  // What's in the file when this copy starts was meant for the copy before a restart
  // (a Done-next must not complete a task twice): only later changes are requests.
  property bool requestPrimed: false

  function sendRequest(request) {
    if (!runtimeReady) return
    request.id = Date.now() + "-" + Math.random().toString(36).slice(2)
    request.at = Date.now()
    lastRequestId = request.id
    requestFile.setText(JSON.stringify(request) + "\n")
  }

  function handleRequest(raw) {
    var request
    try { request = JSON.parse(raw) } catch (e) { return }
    if (!request || !request.id || request.id === lastRequestId) return
    lastRequestId = request.id
    // A request left over from before a restart is stale.
    if (!isOwner || Date.now() - (request.at || 0) > 10000) return
    if (request.action === "skip") {
      if (request.phaseId === phaseId && phase !== "idle") finishPhase()
    } else if (request.action === "switch") {
      if (request.task && request.task.id) applySwitch(request.task, request.complete === true, request.phaseId)
    } else if (request.action === "replayMusic") {
      replayMusic()
    }
  }

  SafeFile {
    id: requestFile
    path: root.runtimeReady ? root.runtimeDir + "/request.json" : ""
    onLoaded: function(text) {
      if (root.requestPrimed) root.handleRequest(text)
      else {
        root.requestPrimed = true
        try { root.lastRequestId = String(JSON.parse(text).id || "") } catch (e) {}
      }
    }
    onLoadFailed: root.requestPrimed = true
  }

  // ---- Music: mpv plays the YouTube live stream through yt-dlp.

  readonly property string mpvSocket: root.runtimeDir + "/mpv.sock"
  readonly property string ytdlpScript: Qt.resolvedUrl("ytdlp.sh").toString().replace(/^file:\/\//, "")
  readonly property string mpvStateScript: Qt.resolvedUrl("mpv-state.lua").toString().replace(/^file:\/\//, "")
  readonly property bool musicWanted: running && channelUrl !== ""
    && (phase === "focus" || (phase === "break" && !stopMusicOnBreak))
  readonly property bool musicShouldPlay: isOwner && musicWanted
  property bool musicStopping: false
  property string playingUrl: ""
  property int musicFailures: 0
  property string ownerMusicState: "idle"   // idle | loading | playing
  property string sharedMusicState: "idle"  // idle | loading | playing
  readonly property string rawMusicState: musicWanted ? (isOwner ? ownerMusicState : sharedMusicState) : "idle"
  property string prevRawMusicState: "idle"
  property bool musicLoading: false
  property string lastMusicStateText: ""

  function setOwnerMusicState(state) {
    if (ownerMusicState === state) return
    ownerMusicState = state
    writeMusicState()
  }

  function writeMusicState() {
    if (!isOwner) {
      lastMusicStateText = ""
      return
    }
    if (!runtimeReady) return
    var text = ownerMusicState + "\n"
    if (text === lastMusicStateText) return
    lastMusicStateText = text
    musicStateFile.setText(text)
  }

  SafeFile {
    id: musicStateFile
    path: root.runtimeReady ? root.runtimeDir + "/music.state" : ""
    maxBytes: 64
    watch: !root.isOwner
    onLoaded: function(text) {
      var s = String(text || "").trim()
      root.sharedMusicState = (s === "loading" || s === "playing") ? s : "idle"
    }
    onLoadFailed: root.sharedMusicState = "idle"
  }

  onRawMusicStateChanged: {
    var prev = prevRawMusicState
    prevRawMusicState = rawMusicState
    if (rawMusicState === "loading") {
      // Network streams always take seconds: show loading right away on fresh start,
      // but wait 300 ms for local sounds (~130 ms) and brief rebuffer/loop blips (~10 ms).
      if (prev === "idle" && streamSelected) {
        musicLoadDelay.stop()
        musicLoading = true
      } else if (!musicLoading) {
        musicLoadDelay.restart()
      }
    } else {
      musicLoadDelay.stop()
      musicLoading = false
    }
  }

  Timer {
    id: musicLoadDelay
    interval: 300
    onTriggered: if (root.rawMusicState === "loading") root.musicLoading = true
  }

  onMusicShouldPlayChanged: syncMusic()
  onChannelUrlChanged: {
    // Another channel gets a fresh start, also after the last one was given up on.
    musicFailures = 0
    if (!musicShouldPlay) syncMusic()
    else if (mpvProc.running) restartMusic()
    else Qt.callLater(syncMusic)
  }

  function syncMusic() {
    if (musicShouldPlay) {
      if (!mpvProc.running) startMusic()
    } else {
      retryTimer.stop()
      restartTimer.stop()
      if (mpvProc.running) stopMusic()
      else setOwnerMusicState("idle")
    }
  }

  // Runs before mpv, then becomes it: an mpv left playing by a shell that
  // crashed still listens on the socket, so it's told to quit first instead
  // of playing alongside the new one. PR_SET_PDEATHSIG (1) lasts into mpv: it gets
  // SIGTERM when the shell dies, so music never plays on without its timer.
  readonly property string quitOldMpv: "import ctypes,os,socket,sys,time\n"
    + "ctypes.CDLL(None).prctl(1,15)\n"
    + "try:\n"
    + "    s=socket.socket(socket.AF_UNIX)\n"
    + "    s.settimeout(1)\n"
    + "    s.connect(sys.argv[1])\n"
    + "    s.sendall(b'{\"command\":[\"quit\"]}\\n')\n"
    + "    s.close()\n"
    + "    time.sleep(0.3)\n"
    + "except OSError:\n"
    + "    pass\n"
    + "os.execvp(sys.argv[2],sys.argv[2:])\n"

  // Only web links (what Add accepts) or the built-in sounds are ever handed to mpv,
  // whatever shell.json says: no file://, edl:// or lavfi filters from settings.
  function playableUrl(url) {
    if (/^https?:\/\/\S+$/i.test(url)) return true
    for (var i = 0; i < ambientSounds.length; i++) if (ambientSounds[i].url === url) return true
    return false
  }

  function startMusic() {
    if (!playableUrl(channelUrl)) {
      console.warn("pomodoro: ignoring a music entry that isn't an http(s) link or a built-in sound")
      setOwnerMusicState("idle")
      return
    }
    retryTimer.stop()
    restartTimer.stop()
    musicStopping = false
    playingUrl = channelUrl
    setOwnerMusicState("loading")
    mpvProc.command = [
      "python3", "-I", "-c", root.quitOldMpv, root.mpvSocket,
      "mpv", "--no-video", "--no-terminal", "--sid=no", "--loop-file=inf",
      "--ytdl-format=bestaudio/best",
      "--script-opts-append=ytdl_hook-ytdl_path=" + root.ytdlpScript,
      "--volume=" + root.volume,
      "--audio-client-name=" + root.playerName,
      "--input-ipc-server=" + root.mpvSocket,
      "--force-media-title=Pomodoro · " + (channelName(playingUrl) || "music"),
      "--script=" + root.mpvStateScript,
      // Everything after this is a file or URL, never an option.
      "--", playingUrl
    ]
    mpvProc.running = true
  }

  function stopMusic(keepLoading) {
    musicStopping = true
    if (!keepLoading) setOwnerMusicState("idle")
    mpvProc.running = false
  }

  function restartMusic() {
    retryTimer.stop()
    if (musicShouldPlay) setOwnerMusicState("loading")
    stopMusic(musicShouldPlay)
    restartTimer.restart()
  }

  // For when the audio went away underneath mpv, e.g. Bluetooth headphones
  // switching to call mode and pausing it; a fresh mpv also rejoins a live stream.
  function replayMusic() {
    if (!isOwner) {
      sendRequest({ action: "replayMusic" })
      return
    }
    musicFailures = 0
    restartMusic()
  }

  // Goes straight to the owner's mpv socket, so any bar's slider works.
  function applyVolume(value) {
    if (!musicWanted || !runtimeReady) return
    volumeProc.command = [
      "python3", "-I", "-c",
      "import socket,sys\ntry:\n s=socket.socket(socket.AF_UNIX)\n s.settimeout(1)\n s.connect(sys.argv[1])\n s.sendall(sys.argv[2].encode()+b'\\n')\n s.close()\nexcept OSError:\n pass\n",
      root.mpvSocket,
      JSON.stringify({ command: ["set_property", "volume", value] })
    ]
    volumeProc.running = true
  }

  Process {
    id: mpvProc
    stdout: SplitParser {
      onRead: function(line) {
        if (root.musicStopping || !root.musicShouldPlay) return
        var l = String(line || "").trim()
        if (l === "pomodoro:playing") root.setOwnerMusicState("playing")
        else if (l === "pomodoro:loading") root.setOwnerMusicState("loading")
        else if (l === "pomodoro:paused") root.setOwnerMusicState("idle")
      }
    }
    onExited: function(exitCode) {
      if (root.musicStopping) {
        // Resumed while the old mpv was still on its way out: start again now.
        if (!restartTimer.running) Qt.callLater(root.syncMusic)
        return
      }
      if (!root.musicShouldPlay) {
        root.setOwnerMusicState("idle")
        return
      }
      // The stream dropped or never started; retry a couple of times.
      root.musicFailures += 1
      if (root.musicFailures <= 2) {
        root.setOwnerMusicState("loading")
        retryTimer.restart()
      } else {
        root.musicFailures = 0
        root.setOwnerMusicState("idle")
        root.notify("󰝛", "Music stopped", "Couldn't play " + (root.channelName(root.playingUrl) || "the stream") + ". The timer keeps running.")
      }
    }
  }

  Process { id: volumeProc }

  // Scrolling over the bar icon: heard at once, saved when the wheel rests.
  property int scrolledVolume: -1

  function scrollVolume(steps) {
    if (!musicWanted) return
    var from = scrolledVolume >= 0 ? scrolledVolume : volume
    scrolledVolume = Math.max(0, Math.min(100, from + steps * 5))
    applyVolume(scrolledVolume)
    volumeRest.restart()
  }

  Timer {
    id: volumeRest
    interval: 1000
    onTriggered: {
      if (root.scrolledVolume >= 0) root.saveSettings({ volume: root.scrolledVolume })
      root.scrolledVolume = -1
    }
  }

  Timer {
    id: retryTimer
    interval: 5000
    onTriggered: if (root.musicShouldPlay && !mpvProc.running) root.startMusic()
  }

  Timer {
    id: restartTimer
    interval: 300
    onTriggered: root.syncMusic()
  }

  // A stream that has been playing for a while counts as healthy again.
  Timer {
    interval: 60000
    repeat: true
    running: mpvProc.running
    onTriggered: root.musicFailures = 0
  }

  Component.onDestruction: if (mpvProc.running) stopMusic()

  // ---- Audio meter: runs only while a panel is open and music is playing.

  readonly property string playerName: "alessandrobelli-pomodoro"
  readonly property string meterScript: Qt.resolvedUrl("meter.py").toString().replace(/^file:\/\//, "")
  readonly property bool meterWanted: showMeter && opened && view === "main" && musicWanted
  property var meterLevels: []

  onMeterWantedChanged: if (!meterWanted) meterLevels = []

  Process {
    running: root.meterWanted
    command: ["python3", "-I", root.meterScript, root.playerName]
    stdout: SplitParser {
      onRead: function(line) {
        if (root.meterWanted) root.meterLevels = String(line).trim().split(" ").map(Number)
      }
    }
  }

  // ---- Channel list editing.

  function addChannel(name, url) {
    var trimmedUrl = String(url || "").trim()
    if (!/^https?:\/\/\S+$/i.test(trimmedUrl)) return false
    var trimmedName = String(name || "").trim() || "Channel " + (channels.length + 1)
    var next = channels.slice()
    next.push({ name: trimmedName, url: trimmedUrl })
    var patch = { channels: next }
    if (channels.length === 0) patch.channel = trimmedUrl
    saveSettings(patch)
    return true
  }

  function removeChannel(index) {
    var removed = channels[index]
    var next = channels.slice()
    next.splice(index, 1)
    var patch = { channels: next }
    if (removed && removed.url === channelUrl) patch.channel = next.length > 0 ? next[0].url : ""
    saveSettings(patch)
  }

  IpcHandler {
    target: root.ipcTarget
    enabled: root.isOwner

    function open(): void { root.openFromHotkey() }
    function close(): void { root.close() }
    function show(): void { root.openFromHotkey() }
    function hide(): void { root.close() }
    function toggle(): void { root.toggle() }
    function startOrPause(): void { root.startOrPause() }
    function reset(): void { root.reset() }
    function skip(): void { root.skip() }
    function extend(): void { root.extend() }
    function pickTask(): void { root.openFromHotkey(); root.openPicker() }
    function doneNext(): void { root.openFromHotkey(); root.switchTask(true) }
    function switchTask(): void { root.openFromHotkey(); root.switchTask(false) }
    function restartMusic(): void { root.replayMusic() }
  }

  // ---- Panel UI.

  readonly property color fg: root.bar ? root.bar.foreground : Commons.Color.foreground
  readonly property string fontFamily: root.bar ? root.bar.fontFamily : Style.font.family

  // The Alessandrite design: regions separate by surface steps rather than
  // lines, and the active thing gets a fill plus a 3px accent bar. The steps are
  // derived from the theme, so other themes get the same treatment; under
  // Alessandrite they land on its own tokens.
  readonly property QtObject skin: QtObject {
    readonly property color bg: Commons.Color.popups.background
    readonly property bool alessandrite: Qt.colorEqual(bg, "#293033")
    readonly property color text: root.fg
    readonly property color muted: alessandrite ? "#b4a793" : Qt.darker(root.fg, 1.35)
    readonly property color faint: alessandrite ? "#9a8c7e" : Qt.darker(root.fg, 1.6)
    readonly property color surface: Qt.darker(bg, 1.2)
    readonly property color raised: Qt.lighter(bg, 1.25)
    readonly property color hover: Qt.rgba(root.fg.r, root.fg.g, root.fg.b, 0.07)
    readonly property color accent: Commons.Color.accent
    readonly property string font: root.fontFamily
    readonly property int gutter: Style.space(10)
  }
  // 24-hour like Omarchy's own clock, unless the settings say otherwise.
  function clockText(ms) {
    return Qt.formatTime(new Date(ms), clock24 ? "HH:mm" : "h:mm AP")
  }

  function lengthText(ms) {
    var minutes = Math.floor(ms / 60000)
    var h = Math.floor(minutes / 60)
    return h === 0 ? minutes + " min" : h + " h" + (minutes % 60 > 0 ? " " + (minutes % 60) + " min" : "")
  }

  readonly property string endText: phase === "idle" ? "Ends at " + clockText(nowMs + leftMs) + " if you start now"
    : paused ? "Ends at " + clockText(nowMs + leftMs) + " if you resume now"
    : "Ends at " + clockText(endsAt)
  readonly property string todayText: todaySessions
    + (dailyGoal > 0 ? " of " + dailyGoal : "") + (dailyGoal === 0 && todaySessions === 1 ? " session" : " sessions")
    + (todayMs > 0 ? " · " + lengthText(todayMs) : "")

  // The bar's tooltip decides by itself whether text is markup, and task titles come
  // from outside, so no tag can be left to start.
  readonly property string barTooltip: {
    if (opened) return ""
    if (phase === "idle") return "Right click to focus for " + focusMinutes + " min"
    var lines = [(phase === "focus" ? "Focus" : longBreak ? "Long break" : "Break")
      + (paused ? ", paused" : ", ends at " + clockText(endsAt))]
    if (phase === "focus" && task && task.title) lines.push(fit(String(task.title).replace(/</g, "‹").replace(/\s+/g, " "), 60))
    if (musicWanted) {
      if (musicLoading) lines.push("Loading " + fit(String(channelName(channelUrl) || "music").replace(/</g, "‹").replace(/\s+/g, " "), 60) + "…")
      else lines.push("Scroll for volume: " + (scrolledVolume >= 0 ? scrolledVolume : volume) + "%")
    }
    return lines.join("\n")
  }

  // The times above follow the clock while the timer itself stands still.
  Timer {
    interval: 10000
    repeat: true
    running: root.opened && !root.running
    triggeredOnStart: true
    onTriggered: root.nowMs = Date.now()
  }

  readonly property bool typing: customField.activeFocus || breakStepper.typing || longBreakStepper.typing
    || longEveryStepper.typing || goalStepper.typing || nameField.activeFocus || urlField.activeFocus || taskSearchField.activeFocus

  property string view: "main"      // main | settings
  property string openSection: ""   // "", "task", "today", "length", "music"; one at a time

  readonly property bool tasksEnabled: hasToken && ticktickLogging
  readonly property bool streamSelected: channels.some(function(c) { return c.url === channelUrl })

  function showView(name) {
    view = name
    pickerOpen = false
    scroller.contentY = 0
    keyCatcher.forceActiveFocus()
  }

  function toggleSection(name) {
    openSection = openSection === name ? "" : name
    pickerOpen = false
    keyCatcher.forceActiveFocus()
    // With no task yet there is nothing to show but the picker.
    if (openSection === "task" && !task) openPicker()
  }

  onOpenedChanged: if (!opened) {
    view = "main"
    pickerOpen = false
  }

  // A borderless button. Selected ones are filled and carry the accent bar,
  // underneath for chips and down the left side for full-width rows.
  component AButton: Rectangle {
    id: aButton
    property QtObject skin
    property string iconText: ""
    property string text: ""
    property string tooltipText: ""
    property bool selected: false
    property bool filled: false
    property bool row: false
    property real iconSize: Style.font.icon
    signal clicked()

    implicitWidth: aContent.implicitWidth + Style.space(row || text === "" ? 16 : 24)
    implicitHeight: Style.space(32)
    color: selected ? skin.raised
      : filled ? (aMouse.containsMouse ? Qt.tint(skin.raised, skin.hover) : skin.raised)
      : aMouse.containsMouse ? skin.hover : "transparent"
    opacity: enabled ? 1 : 0.4
    Behavior on color { ColorAnimation { duration: Style.duration(120) } }

    Row {
      id: aContent
      anchors.verticalCenter: parent.verticalCenter
      x: aButton.row ? aButton.skin.gutter : Math.round((aButton.width - width) / 2)
      spacing: Style.space(8)

      Text {
        id: aIcon
        visible: aButton.iconText !== ""
        anchors.verticalCenter: parent.verticalCenter
        textFormat: Text.PlainText
        text: aButton.iconText
        color: aButton.selected ? aButton.skin.accent : aButton.skin.text
        font.family: aButton.skin.font
        font.pixelSize: aButton.iconSize
      }
      Text {
        visible: aButton.text !== ""
        anchors.verticalCenter: parent.verticalCenter
        width: aButton.row ? Math.max(0, aButton.width - aButton.skin.gutter * 2 - (aIcon.visible ? aIcon.width + aContent.spacing : 0)) : implicitWidth
        elide: Text.ElideRight
        textFormat: Text.PlainText
        text: aButton.text
        color: aButton.selected || aButton.filled || aButton.row ? aButton.skin.text : aButton.skin.muted
        font.family: aButton.skin.font
        font.pixelSize: Style.font.bodySmall
        font.weight: aButton.selected ? Font.DemiBold : Font.Normal
      }
    }

    Rectangle {
      visible: aButton.selected
      anchors.left: parent.left
      anchors.bottom: parent.bottom
      width: aButton.row ? Style.space(3) : parent.width
      height: aButton.row ? parent.height : Style.space(3)
      color: aButton.skin.accent
    }

    MouseArea {
      id: aMouse
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onClicked: aButton.clicked()
    }

    PanelToolTip {
      visible: aButton.tooltipText !== "" && aMouse.containsMouse
      text: aButton.tooltipText
      fontFamily: aButton.skin.font
    }
  }

  // Pick one of a few: equal cells filling the width.
  component ASegments: Rectangle {
    id: aSegments
    property QtObject skin
    property var options: []   // [{ value, label }]
    property string value: ""
    signal picked(string value)

    implicitHeight: Style.space(32)
    color: skin.bg

    Row {
      Repeater {
        model: aSegments.options

        AButton {
          required property var modelData
          width: aSegments.width / aSegments.options.length
          height: aSegments.height
          skin: aSegments.skin
          text: modelData.label
          selected: aSegments.value === String(modelData.value)
          onClicked: aSegments.picked(String(modelData.value))
        }
      }
    }
  }

  // A number with a button on each side; zeroText names what 0 means.
  component AStepper: Row {
    id: aStepper
    property QtObject skin
    property int value: 0
    property int from: 1
    property int to: 120
    property string zeroText: "0"
    readonly property bool typing: aStepperField.activeFocus
    signal picked(int value)
    signal finished()

    spacing: Style.space(4)

    AButton {
      width: Style.space(48)
      skin: aStepper.skin
      filled: true
      iconText: "󰍴"
      enabled: aStepper.value > aStepper.from
      onClicked: aStepper.picked(aStepper.value - 1)
    }
    AField {
      id: aStepperField
      width: aStepper.width - Style.space(96) - aStepper.spacing * 2
      skin: aStepper.skin
      horizontalAlignment: TextInput.AlignHCenter
      validator: IntValidator { bottom: aStepper.from; top: aStepper.to }
      onActiveFocusChanged: if (activeFocus) {
        text = String(aStepper.value)
        selectAll()
      }
      onAccepted: {
        if (acceptableInput) aStepper.picked(parseInt(text, 10))
        aStepper.finished()
      }
      Keys.onEscapePressed: aStepper.finished()
      // Typing replaces text, so follow the setting only while not typing.
      Binding on text {
        when: !aStepperField.activeFocus
        value: aStepper.value === 0 ? aStepper.zeroText : String(aStepper.value)
      }
    }
    AButton {
      width: Style.space(48)
      skin: aStepper.skin
      filled: true
      iconText: "󰐕"
      enabled: aStepper.value < aStepper.to
      onClicked: aStepper.picked(aStepper.value + 1)
    }
  }

  // A recessed field; the accent ring only shows while typing in it.
  component AField: TextField {
    id: aField
    property QtObject skin
    implicitHeight: Style.space(32)
    leftPadding: skin.gutter
    rightPadding: skin.gutter
    foreground: skin.text
    placeholderTextColor: skin.faint
    font.family: skin.font
    font.pixelSize: Style.font.bodySmall
    background: Rectangle {
      color: aField.skin.bg
      radius: Style.space(4)
      border.width: aField.activeFocus ? 2 : 0
      border.color: aField.skin.accent
    }
  }

  // Small uppercase label, as above Obsidian's properties.
  component ALabel: Text {
    property QtObject skin
    textFormat: Text.PlainText
    color: skin.muted
    font.family: skin.font
    font.pixelSize: Style.font.caption
    font.capitalization: Font.AllUppercase
    font.letterSpacing: 0.7
  }

  // A recessed panel around related controls.
  component ACard: Rectangle {
    id: aCard
    property QtObject skin
    default property alias content: aCardColumn.data
    implicitHeight: aCardColumn.implicitHeight + Style.space(16)
    radius: Style.space(8)
    color: skin.surface

    Column {
      id: aCardColumn
      x: aCard.skin.gutter
      y: Style.space(8)
      width: parent.width - aCard.skin.gutter * 2
      spacing: Style.space(8)
    }
  }

  component AMeter: Canvas {
    id: aMeter
    property QtObject skin
    property var levels: []
    readonly property int bands: 24
    property var shown: []
    property var peaks: []
    property var holds: []
    property real lastFrame: 0
    property string drawn: ""
    property bool loading: false
    property bool animate: false
    property real loadPhase: 0

    implicitHeight: Style.space(30)

    onLoadingChanged: {
      if (loading) loadPhase = 0
      drawn = ""
      requestPaint()
    }

    Timer {
      interval: 55
      repeat: true
      running: aMeter.loading && aMeter.animate && !Style.reduceMotion
      onTriggered: {
        aMeter.loadPhase = (aMeter.loadPhase + 0.032) % 1.0
        aMeter.requestPaint()
      }
    }

    onLevelsChanged: {
      // Speeds are per second, so the motion is the same at any frame rate.
      var now = Date.now()
      var elapsed = Math.max(0, Math.min(0.1, (now - lastFrame) / 1000))
      lastFrame = now
      var rows = Math.floor(height / 3)
      var nextShown = [], nextPeaks = [], nextHolds = [], picture = ""
      for (var i = 0; i < bands; i++) {
        var level = (levels[i] || 0) / 100
        // Bars jump up at once and fall back gradually.
        var bar = levels.length ? Math.max(level, (shown[i] || 0) - 2.6 * elapsed) : 0
        var peak = peaks[i] || 0
        var hold = holds[i] || 0
        if (bar >= peak) { peak = bar; hold = 0.45 }
        else if (hold > 0) hold -= elapsed
        else peak = Math.max(bar, peak - 0.9 * elapsed)
        if (!levels.length) peak = 0
        nextShown.push(bar)
        nextPeaks.push(peak)
        nextHolds.push(hold)
        picture += Math.round(bar * rows) + "," + Math.round(peak * rows) + " "
      }
      shown = nextShown
      peaks = nextPeaks
      holds = nextHolds
      // Most small changes don't light or clear a segment.
      if (!loading && picture !== drawn) {
        drawn = picture
        requestPaint()
      }
    }

    onWidthChanged: requestPaint()

    onPaint: {
      var ctx = getContext("2d")
      ctx.clearRect(0, 0, width, height)
      var gap = 2, step = 3
      var w = (width - gap * (bands - 1)) / bands
      var rows = Math.floor(height / step)
      var t = loadPhase < 0.5 ? loadPhase * 2 : (1 - loadPhase) * 2
      var s = t * t * (3 - 2 * t)
      var center = s * (bands - 1)
      for (var i = 0; i < bands; i++) {
        var x = Math.round(i * (w + gap))
        var bw = Math.round(i * (w + gap) + w) - x
        // The bottom row stays lit faintly, so the meter is there in silence.
        ctx.fillStyle = skin.raised
        ctx.fillRect(x, height - 2, bw, 2)
        if (loading) {
          ctx.fillStyle = skin.accent
          if (Style.reduceMotion) {
            if (i >= 9 && i <= 14) ctx.fillRect(x, height - 2, bw, 2)
          } else {
            var d = i - center
            var litLoad = Math.round(3 * Math.exp(-(d * d) / 5.5))
            for (var rl = 0; rl < litLoad; rl++) ctx.fillRect(x, height - rl * step - 2, bw, 2)
          }
        } else {
          ctx.fillStyle = skin.accent
          var lit = Math.round((shown[i] || 0) * rows)
          for (var r = 0; r < lit; r++) ctx.fillRect(x, height - r * step - 2, bw, 2)
          var top = Math.round((peaks[i] || 0) * rows)
          if (top > 0) {
            ctx.fillStyle = skin.text
            ctx.fillRect(x, height - (top - 1) * step - 2, bw, 2)
          }
        }
      }
    }
  }

  // A section that opens and closes; closed, it still says what's set.
  component ASection: Rectangle {
    id: aSection
    property QtObject skin
    property string title: ""
    property string summary: ""
    property bool expanded: false
    property bool busy: false
    property bool animateBusy: false
    default property alias content: aBody.data
    signal clicked()

    implicitHeight: aHeader.height + (expanded ? aBody.implicitHeight + Style.space(6) + skin.gutter : 0)
    radius: Style.space(8)
    color: expanded ? skin.surface : "transparent"
    Behavior on color { ColorAnimation { duration: Style.duration(120) } }

    Rectangle {
      id: aHeader
      width: parent.width
      height: Style.space(34)
      radius: Style.space(4)
      color: aSection.expanded ? aSection.skin.raised
        : aHeaderMouse.containsMouse ? aSection.skin.hover : "transparent"

      Rectangle {
        visible: aSection.expanded
        width: Style.space(3)
        height: parent.height
        color: aSection.skin.accent
      }
      Text {
        id: aChevron
        x: aSection.skin.gutter
        anchors.verticalCenter: parent.verticalCenter
        textFormat: Text.PlainText
        text: aSection.expanded ? "󰅀" : "󰅂"
        color: aSection.skin.muted
        font.family: aSection.skin.font
        font.pixelSize: Style.font.body
      }
      Text {
        id: aTitle
        anchors.left: aChevron.right
        anchors.leftMargin: Style.space(8)
        anchors.verticalCenter: parent.verticalCenter
        textFormat: Text.PlainText
        text: aSection.title
        color: aSection.skin.text
        font.family: aSection.skin.font
        font.pixelSize: Style.font.body
        font.weight: aSection.expanded ? Font.DemiBold : Font.Normal
      }
      Row {
        id: aSummaryRow
        anchors.left: aTitle.right
        anchors.leftMargin: Style.space(12)
        anchors.right: parent.right
        anchors.rightMargin: aSection.skin.gutter
        anchors.verticalCenter: parent.verticalCenter
        layoutDirection: Qt.RightToLeft
        spacing: Style.space(6)

        Text {
          id: aSummary
          width: Math.min(implicitWidth, Math.max(0, aSummaryRow.width - (aSpinner.visible ? aSpinner.width + aSummaryRow.spacing : 0)))
          anchors.verticalCenter: parent.verticalCenter
          horizontalAlignment: Text.AlignRight
          elide: Text.ElideRight
          textFormat: Text.PlainText
          text: aSection.summary
          color: aSection.skin.muted
          font.family: aSection.skin.font
          font.pixelSize: Style.font.bodySmall
        }
        Text {
          id: aSpinner
          visible: aSection.busy
          anchors.verticalCenter: parent.verticalCenter
          textFormat: Text.PlainText
          text: "󰦖"
          color: aSection.skin.accent
          font.family: aSection.skin.font
          font.pixelSize: Style.font.bodySmall

          RotationAnimator on rotation {
            running: aSection.busy && aSection.animateBusy && !Style.reduceMotion && Style.duration(800) > 0
            from: 0; to: 360
            duration: Style.duration(800)
            loops: Animation.Infinite
          }
        }
      }
      MouseArea {
        id: aHeaderMouse
        anchors.fill: parent
        hoverEnabled: true
        cursorShape: Qt.PointingHandCursor
        onClicked: aSection.clicked()
      }
    }

    Column {
      id: aBody
      visible: aSection.expanded
      x: aSection.skin.gutter
      y: aHeader.height + Style.space(6)
      width: parent.width - aSection.skin.gutter * 2
      spacing: Style.space(8)
    }
  }

  // A one-line on/off setting with a square switch.
  component ASetting: Rectangle {
    id: aSetting
    property QtObject skin
    property string label: ""
    property bool checked: false
    signal clicked()

    implicitHeight: Style.space(32)
    color: aSettingMouse.containsMouse ? skin.hover : "transparent"

    Text {
      anchors.left: parent.left
      anchors.leftMargin: aSetting.skin.gutter
      anchors.right: aTrack.left
      anchors.rightMargin: Style.space(8)
      anchors.verticalCenter: parent.verticalCenter
      elide: Text.ElideRight
      textFormat: Text.PlainText
      text: aSetting.label
      color: aSetting.skin.text
      font.family: aSetting.skin.font
      font.pixelSize: Style.font.bodySmall
    }
    Rectangle {
      id: aTrack
      anchors.right: parent.right
      anchors.rightMargin: aSetting.skin.gutter
      anchors.verticalCenter: parent.verticalCenter
      width: Style.space(34)
      height: Style.space(18)
      color: aSetting.skin.raised

      Rectangle {
        width: Style.space(12)
        height: width
        x: aSetting.checked ? parent.width - width - Style.space(3) : Style.space(3)
        anchors.verticalCenter: parent.verticalCenter
        color: aSetting.checked ? aSetting.skin.accent : aSetting.skin.faint
        Behavior on x { NumberAnimation { duration: Style.duration(120) } }
        Behavior on color { ColorAnimation { duration: Style.duration(120) } }
      }
    }
    MouseArea {
      id: aSettingMouse
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onClicked: aSetting.clicked()
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: root.anchorItem
    owner: root.barIdentity
    bar: root.bar
    open: root.opened
    centerOnBar: true
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(380))
    contentHeight: panel.fittedContentHeight(page.implicitHeight)

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      blocked: root.typing
      onActivateRequested: root.startOrPause()
      onCloseRequested: root.view === "settings" ? root.showView("main") : root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }

      // Whatever doesn't fit on the screen scrolls instead of spilling past it.
      Flickable {
        id: scroller
        anchors.fill: parent
        clip: true
        contentWidth: width
        contentHeight: page.implicitHeight
        boundsBehavior: Flickable.StopAtBounds
        interactive: contentHeight > height
        onContentHeightChanged: returnToBounds()

        Column {
          id: page
          width: scroller.width
          spacing: Style.space(4)

          // A slim title bar, so the countdown stays the first thing seen.
          Item {
            width: parent.width
            height: viewButton.height

            ALabel {
              anchors.left: parent.left
              anchors.leftMargin: root.skin.gutter
              anchors.verticalCenter: parent.verticalCenter
              skin: root.skin
              font.pixelSize: Math.round(Style.font.caption * 0.9)
              text: root.view === "settings" ? "Settings"
                : root.phase === "idle" ? "Ready"
                : (root.phase === "break" ? (root.longBreak ? "Long break" : "Break")
                    : "Focus" + (cycleDots.visible ? "" : " · session " + (root.sessionsDone + 1)))
                  + (root.paused ? " · paused" : "")
            }

            // The way to the long break: done, the one that's on, still to come.
            Row {
              id: cycleDots
              anchors.centerIn: parent
              spacing: Style.space(6)
              visible: root.view === "main" && root.phase !== "idle" && root.longBreakEvery > 1

              Repeater {
                model: cycleDots.visible ? root.longBreakEvery : 0

                Rectangle {
                  required property int index
                  readonly property bool done: index < root.cycleDone
                  readonly property bool current: root.phase === "focus" && index === root.cycleDone
                  width: Style.space(7)
                  height: width
                  radius: width / 2
                  color: done ? root.skin.accent : current ? "transparent" : root.skin.raised
                  border.width: current ? Math.max(1, Style.space(2)) : 0
                  border.color: root.skin.accent
                }
              }
            }

            AButton {
              id: viewButton
              anchors.right: parent.right
              // The glyph, not the button's box, sits on the margin.
              anchors.rightMargin: root.skin.gutter - Style.space(5)
              width: iconSize + Style.space(10)
              height: Style.space(20)
              iconSize: Style.font.bodySmall
              skin: root.skin
              iconText: root.view === "settings" ? "󰁍" : "󰒓"
              tooltipText: root.view === "settings" ? "Back" : "Settings"
              onClicked: root.showView(root.view === "settings" ? "main" : "settings")
            }
          }

          // ---- Main view: the timer, then one section open at a time.
          Column {
            width: parent.width
            spacing: Style.space(6)
            visible: root.view === "main"

            Text {
              id: countdown
              anchors.horizontalCenter: parent.horizontalCenter
              textFormat: Text.PlainText
              text: root.timeText
              color: root.phase === "break" ? root.skin.accent : root.skin.text
              opacity: root.paused ? 0.6 : 1
              font.family: root.fontFamily
              // Hero countdown; deliberately outside the Style.font.* scale.
              font.pixelSize: 56
              font.bold: true
            }

            Text {
              anchors.horizontalCenter: parent.horizontalCenter
              bottomPadding: Style.space(4)
              textFormat: Text.PlainText
              text: root.endText
              color: root.skin.muted
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
            }

            AMeter {
              visible: root.showMeter && root.channelUrl !== ""
              x: root.skin.gutter
              width: parent.width - root.skin.gutter * 2
              skin: root.skin
              levels: root.meterLevels
              loading: root.musicLoading
              animate: root.opened && root.view === "main" && visible
            }

            Rectangle {
              x: root.skin.gutter
              width: parent.width - root.skin.gutter * 2
              height: Style.space(4)
              color: root.skin.surface

              Rectangle {
                width: parent.width * root.progress
                height: parent.height
                color: root.skin.accent
                // No animation: it would restart on every tick, so the shell would redraw
                // 60 times a second for a bar that moves a pixel every few seconds.
              }
            }

            Row {
              id: controls
              x: root.skin.gutter
              width: parent.width - root.skin.gutter * 2
              topPadding: Style.space(4)
              spacing: Style.space(4)
              readonly property real cell: (width - spacing * 3) / 4

              AButton {
                width: controls.cell
                skin: root.skin
                filled: true
                iconText: root.running ? "󰏤" : "󰐊"
                text: root.running ? "Pause" : (root.phase === "idle" ? "Start" : "Resume")
                onClicked: root.startOrPause()
              }
              AButton {
                width: controls.cell
                skin: root.skin
                filled: true
                text: "+5 min"
                enabled: root.phase !== "idle"
                onClicked: root.extend()
              }
              // Ends this phase early, so it's named after what comes next.
              AButton {
                width: controls.cell
                skin: root.skin
                filled: true
                iconText: root.phase === "break" ? "󰔛" : "󰅶"
                text: root.phase === "break" ? "Focus" : "Break"
                enabled: root.phase !== "idle"
                onClicked: root.skip()
              }
              AButton {
                width: controls.cell
                skin: root.skin
                filled: true
                iconText: "󰑐"
                text: "Reset"
                enabled: root.phase !== "idle"
                onClicked: root.reset()
              }
            }

            Item { width: 1; height: Style.space(2) }

            // ---- TickTick task this session counts towards.
            ASection {
              width: parent.width
              visible: root.tasksEnabled
              skin: root.skin
              title: "Task"
              summary: root.task ? root.task.title : "None"
              expanded: root.openSection === "task"
              onClicked: root.toggleSection("task")

              Text {
                visible: !!root.task && !root.pickerOpen
                width: parent.width
                textFormat: Text.PlainText
                text: root.task ? root.task.title + (root.task.project ? "  · " + root.task.project : "") : ""
                color: root.skin.muted
                wrapMode: Text.WordWrap
                maximumLineCount: 3
                elide: Text.ElideRight
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
              }

              Row {
                id: taskActions
                width: parent.width
                spacing: Style.space(4)
                visible: !root.pickerOpen && !!root.task
                readonly property real cell: (width - spacing * 2) / 3

                AButton {
                  width: taskActions.cell
                  skin: root.skin
                  filled: true
                  iconText: "󰄬"
                  text: "Done, next"
                  onClicked: root.switchTask(true)
                }
                AButton {
                  width: taskActions.cell
                  skin: root.skin
                  filled: true
                  iconText: "󰒭"
                  text: "Switch"
                  onClicked: root.switchTask(false)
                }
                AButton {
                  width: taskActions.cell
                  skin: root.skin
                  filled: true
                  iconText: "󰅖"
                  text: "No task"
                  onClicked: root.chooseTask(null)
                }
              }

              AButton {
                visible: !root.pickerOpen && !root.task
                width: parent.width
                skin: root.skin
                filled: true
                iconText: "󰐕"
                text: "Pick a TickTick task"
                onClicked: root.openPicker()
              }

              // Picker: search box plus results; empty search lists the next two weeks.
              Column {
                width: parent.width
                spacing: Style.space(2)
                visible: root.pickerOpen

                AField {
                  id: taskSearchField
                  width: parent.width
                  skin: root.skin
                  placeholderText: "Search tasks… (empty = due soon)"
                  text: root.taskQuery
                  onTextEdited: {
                    root.taskQuery = text
                    searchDebounce.restart()
                  }
                  onAccepted: if (root.taskResults.length > 0) root.chooseTask(root.taskResults[0])
                  Keys.onEscapePressed: {
                    root.pickerOpen = false
                    keyCatcher.forceActiveFocus()
                  }
                }

                Text {
                  visible: root.taskStatus !== ""
                  textFormat: Text.PlainText
                  text: root.taskStatus === "loading" ? "Loading…"
                    : (root.taskStatus === "empty" ? "No matching tasks" : "Couldn't reach TickTick")
                  color: root.skin.muted
                  topPadding: Style.space(4)
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                }

                Repeater {
                  model: root.taskStatus === "" ? root.taskResults.slice(0, 8) : []

                  AButton {
                    required property var modelData
                    x: -root.skin.gutter
                    width: parent.width + root.skin.gutter * 2
                    skin: root.skin
                    row: true
                    iconText: "󰄱"
                    text: modelData.title + (modelData.project ? "  · " + modelData.project : "")
                    selected: !!root.task && root.task.id === modelData.id
                    onClicked: root.chooseTask(modelData)
                  }
                }
              }
            }

            // ---- What today adds up to, and the goal for it.
            ASection {
              width: parent.width
              skin: root.skin
              title: "Today"
              summary: root.todayText
              expanded: root.openSection === "today"
              onClicked: root.toggleSection("today")

              Rectangle {
                visible: root.dailyGoal > 0
                width: parent.width
                height: Style.space(4)
                color: root.skin.raised

                Rectangle {
                  width: parent.width * Math.min(1, root.todaySessions / Math.max(1, root.dailyGoal))
                  height: parent.height
                  color: root.skin.accent
                }
              }

              ALabel { skin: root.skin; text: "Daily goal (sessions)" }

              AStepper {
                id: goalStepper
                width: parent.width
                skin: root.skin
                from: 0
                to: 30
                zeroText: "No goal"
                value: root.dailyGoal
                onPicked: function(v) { root.saveSettings({ dailyGoal: v }) }
                onFinished: keyCatcher.forceActiveFocus()
              }
            }

            // ---- Focus and break length.
            ASection {
              width: parent.width
              skin: root.skin
              title: "Length"
              summary: root.focusMinutes + " / " + root.breakMinutes
                + (root.longBreakEvery > 0 ? " / " + root.longBreakMinutes : "") + " min"
              expanded: root.openSection === "length"
              onClicked: root.toggleSection("length")

              ALabel { skin: root.skin; text: "Focus" }

              ASegments {
                id: presetRow
                property bool customOpen: false
                readonly property bool custom: customOpen || root.customDuration
                width: parent.width
                skin: root.skin
                options: root.presets.map(function(m) { return { value: String(m), label: String(m) } })
                  .concat([{ value: "custom", label: "Custom" }])
                value: custom ? "custom" : String(root.focusMinutes)
                onPicked: function(v) {
                  customOpen = v === "custom"
                  if (customOpen) customField.forceActiveFocus()
                  else root.saveSettings({ focusMinutes: parseInt(v, 10) })
                }
              }

              AField {
                id: customField
                visible: presetRow.custom
                width: parent.width
                skin: root.skin
                placeholderText: "Minutes"
                horizontalAlignment: TextInput.AlignHCenter
                text: root.customDuration ? String(root.focusMinutes) : ""
                validator: IntValidator { bottom: 1; top: 600 }
                onAccepted: {
                  if (acceptableInput) root.saveSettings({ focusMinutes: parseInt(text, 10) })
                  keyCatcher.forceActiveFocus()
                }
                Keys.onEscapePressed: keyCatcher.forceActiveFocus()
              }

              ALabel { skin: root.skin; text: "Break (minutes)" }

              AStepper {
                id: breakStepper
                width: parent.width
                skin: root.skin
                value: root.breakMinutes
                onPicked: function(v) { root.saveSettings({ breakMinutes: v }) }
                onFinished: keyCatcher.forceActiveFocus()
              }

              ALabel { skin: root.skin; text: "Long break after (sessions)" }

              AStepper {
                id: longEveryStepper
                width: parent.width
                skin: root.skin
                from: 0
                to: 12
                zeroText: "Never"
                value: root.longBreakEvery
                onPicked: function(v) { root.saveSettings({ longBreakEvery: v }) }
                onFinished: keyCatcher.forceActiveFocus()
              }

              ALabel { visible: root.longBreakEvery > 0; skin: root.skin; text: "Long break (minutes)" }

              AStepper {
                id: longBreakStepper
                visible: root.longBreakEvery > 0
                width: parent.width
                skin: root.skin
                value: root.longBreakMinutes
                onPicked: function(v) { root.saveSettings({ longBreakMinutes: v }) }
                onFinished: keyCatcher.forceActiveFocus()
              }

              Text {
                visible: root.phase !== "idle"
                textFormat: Text.PlainText
                text: "Changes apply from the next session."
                color: root.skin.muted
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
              }
            }

            // ---- Music.
            ASection {
              width: parent.width
              skin: root.skin
              title: "Music"
              busy: root.musicLoading
              animateBusy: root.opened && root.view === "main"
              summary: root.channelUrl === "" ? "No music" : root.musicLoading ? (root.channelName(root.channelUrl) ? "Loading · " + root.channelName(root.channelUrl) : "Loading…") : root.channelName(root.channelUrl)
              expanded: root.openSection === "music"
              onClicked: root.toggleSection("music")

              Column {
                width: parent.width
                spacing: Style.space(2)

                Repeater {
                  model: root.channels

                  AButton {
                    required property var modelData
                    x: -root.skin.gutter
                    width: parent.width + root.skin.gutter * 2
                    skin: root.skin
                    row: true
                    iconText: "󰎈"
                    text: modelData.name
                    selected: root.channelUrl === modelData.url
                    onClicked: root.saveSettings({ channel: modelData.url })
                  }
                }
              }

              ALabel { skin: root.skin; text: "Ambient" }

              ASegments {
                width: parent.width
                skin: root.skin
                options: [
                  { value: root.ambientSounds[0].url, label: "Rain" },
                  { value: root.ambientSounds[1].url, label: "Roof" },
                  { value: root.ambientSounds[2].url, label: "White" },
                  { value: root.ambientSounds[3].url, label: "Brown" },
                  { value: "", label: "Off" }
                ]
                value: root.channelUrl
                onPicked: function(v) { root.saveSettings({ channel: v }) }
              }

              ALabel { skin: root.skin; text: "Volume  " + Math.round(volumeSlider.liveValue) + "%" }

              PanelSlider {
                id: volumeSlider
                bar: root.bar
                x: -knobSize / 2
                width: parent.width + knobSize
                height: Style.space(20)
                minimum: 0
                maximum: 100
                step: 5
                integer: true
                value: root.volume
                trackColor: root.skin.raised
                fillColor: root.skin.accent
                knobColor: root.skin.text
                onMoved: function(v) { root.applyVolume(Math.round(v)) }
                onReleased: function(v) { root.saveSettings({ volume: Math.round(v) }) }
              }

              AButton {
                visible: root.musicWanted
                width: parent.width
                skin: root.skin
                filled: true
                iconText: "󰑐"
                text: "Restart music"
                onClicked: root.replayMusic()
              }
            }
          }

          // ---- Settings view.
          Column {
            width: parent.width
            spacing: Style.space(8)
            visible: root.view === "settings"

            ACard {
              width: parent.width
              skin: root.skin

              Column {
                x: -root.skin.gutter
                width: parent.width + root.skin.gutter * 2

                ASetting {
                  width: parent.width
                  skin: root.skin
                  label: "Stop music during breaks"
                  checked: root.stopMusicOnBreak
                  onClicked: root.saveSettings({ stopMusicOnBreak: !root.stopMusicOnBreak })
                }
                ASetting {
                  width: parent.width
                  skin: root.skin
                  label: "Auto-start next focus"
                  checked: root.autoContinue
                  onClicked: root.saveSettings({ autoContinue: !root.autoContinue })
                }
                ASetting {
                  width: parent.width
                  skin: root.skin
                  label: "Audio meter"
                  checked: root.showMeter
                  onClicked: root.saveSettings({ meter: !root.showMeter })
                }
                ASetting {
                  width: parent.width
                  skin: root.skin
                  label: "24-hour times"
                  checked: root.clock24
                  onClicked: root.saveSettings({ clock24: !root.clock24 })
                }
                ASetting {
                  width: parent.width
                  skin: root.skin
                  label: "Chime when a timer ends"
                  checked: root.chime
                  onClicked: root.saveSettings({ chime: !root.chime })
                }
                ASetting {
                  visible: root.hasToken
                  width: parent.width
                  skin: root.skin
                  label: "Log sessions to TickTick"
                  checked: root.ticktickLogging
                  onClicked: root.saveSettings({ ticktick: !root.ticktickLogging })
                }
              }
            }

            ACard {
              width: parent.width
              skin: root.skin

              ALabel { skin: root.skin; text: "Channels" }

              Repeater {
                model: root.channels

                Item {
                  required property var modelData
                  required property int index
                  width: parent.width
                  height: Math.max(channelText.implicitHeight, removeButton.height)

                  Column {
                    id: channelText
                    anchors.left: parent.left
                    anchors.right: removeButton.left
                    anchors.rightMargin: Style.space(8)
                    anchors.verticalCenter: parent.verticalCenter

                    Text {
                      width: parent.width
                      textFormat: Text.PlainText
                      text: modelData.name
                      color: root.skin.text
                      elide: Text.ElideRight
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.bodySmall
                    }
                    Text {
                      width: parent.width
                      textFormat: Text.PlainText
                      text: modelData.url.replace(/^https?:\/\/(www\.)?/, "")
                      color: root.skin.muted
                      elide: Text.ElideMiddle
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                    }
                  }

                  AButton {
                    id: removeButton
                    anchors.right: parent.right
                    anchors.rightMargin: -Style.space(8)
                    anchors.verticalCenter: parent.verticalCenter
                    skin: root.skin
                    iconText: "󰆴"
                    tooltipText: "Remove"
                    onClicked: root.removeChannel(index)
                  }
                }
              }

              AField {
                id: nameField
                width: parent.width
                skin: root.skin
                placeholderText: "Name (e.g. Jazz radio)"
                onAccepted: urlField.forceActiveFocus()
                Keys.onEscapePressed: keyCatcher.forceActiveFocus()
              }

              Row {
                width: parent.width
                spacing: Style.space(6)

                AField {
                  id: urlField
                  width: parent.width - addButton.width - parent.spacing
                  anchors.verticalCenter: parent.verticalCenter
                  skin: root.skin
                  placeholderText: "YouTube link"
                  onAccepted: addButton.add()
                  Keys.onEscapePressed: keyCatcher.forceActiveFocus()
                }

                AButton {
                  id: addButton
                  anchors.verticalCenter: parent.verticalCenter
                  skin: root.skin
                  filled: true
                  iconText: "󰐕"
                  text: "Add"
                  function add() {
                    if (root.addChannel(nameField.text, urlField.text)) {
                      nameField.text = ""
                      urlField.text = ""
                      keyCatcher.forceActiveFocus()
                    }
                  }
                  onClicked: add()
                }
              }
            }
          }
        }
      }
    }
  }
}
