#!/bin/sh
# yt-dlp for the plugin's mpv, ended together with it.
#
# mpv goes away at once when the music stops, but a yt-dlp still looking up the
# stream would run on for seconds, and quick clicks would pile them up. The death
# signal is sent by the kernel, so it also works when mpv is killed or crashes.
exec setpriv --pdeathsig TERM yt-dlp "$@"
