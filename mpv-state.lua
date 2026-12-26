-- Reports mpv's playback state (loading, playing, paused) on stdout,
-- only when it changes, so the Pomodoro panel can show a loading indicator.
local last = nil

local function report()
  local state
  if not mp.get_property_bool("core-idle") then
    state = "playing"
  elseif mp.get_property_bool("pause") then
    state = "paused"
  else
    state = "loading"
  end
  if state ~= last then
    last = state
    io.stdout:write("pomodoro:" .. state .. "\n")
    io.stdout:flush()
  end
end

mp.observe_property("core-idle", "bool", report)
mp.observe_property("pause", "bool", report)
