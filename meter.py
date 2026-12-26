#!/usr/bin/env python3
"""Spectrum levels of the Pomodoro music, for the panel's meter.

Usage: meter.py PLAYER_NODE_NAME

Prints one line per frame: space-separated band levels from 0 to 100.
The recorder is started unconnected and then linked by hand to the player's
output ports only, so it can never pick up a microphone or another app.
"""

import array
import cmath
import ctypes
import math
import os
import re
import select
import signal
import subprocess
import sys
import threading
import time

RATE = 22050
SIZE = 1024          # samples looked at per frame (46 ms)
HOP = 440            # new samples per frame: windows overlap, about 47 frames a second
# One default PipeWire cycle. Asking for less would make the whole audio graph,
# the music included, wake up more often.
LATENCY = "22ms"
BANDS = 24
LOW, HIGH = 60.0, 8000.0
RANGE_DB = 36.0

if len(sys.argv) < 2 or not re.fullmatch(r"[A-Za-z0-9._-]{1,128}", sys.argv[1]):
    sys.exit(1)
player = sys.argv[1]
node = "%s-meter-%d" % (player, os.getpid())


parent = os.getpid()


def die_with_parent():
    ctypes.CDLL(None).prctl(1, signal.SIGKILL)  # PR_SET_PDEATHSIG
    if os.getppid() != parent:  # it was gone before the line above
        os._exit(1)


recorder = subprocess.Popen(
    # Unbuffered, or it holds back 4 KB (93 ms of sound) before writing any.
    ["stdbuf", "-o0", "pw-record", "--target", "0", "--rate", str(RATE), "--channels", "1",
     "--format", "s16", "--raw", "--latency", LATENCY,
     "-P", '{ node.name = "%s", node.autoconnect = false }' % node, "-"],
    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, preexec_fn=die_with_parent)


def stop(*_):
    recorder.kill()
    os._exit(0)


signal.signal(signal.SIGTERM, stop)
signal.signal(signal.SIGINT, stop)
ctypes.CDLL(None).prctl(1, signal.SIGTERM)  # PR_SET_PDEATHSIG


def keep_linked():
    # The player gets new ports every time the music restarts, and PipeWire may give
    # them the numbers of the old ones, so what is linked is always asked for afresh.
    waited = 0
    while recorder.poll() is None:
        ours, linked = [], set()
        try:
            port_id = ""
            for line in subprocess.run(["pw-link", "-o", "-l", "-I"], capture_output=True,
                                       text=True, timeout=5).stdout.split("\n"):
                number, _, rest = line.strip().partition(" ")
                rest = rest.strip()
                if rest.startswith("|->"):
                    if rest.endswith(" " + node + ":input_MONO"):
                        linked.add(port_id)
                else:
                    port_id = number
                    if rest.startswith(player + ":"):
                        ours.append(port_id)
            for port_id in ours:
                # Fails until the recorder's own port is there; then it's tried again.
                if port_id not in linked and subprocess.run(
                        ["pw-link", port_id, node + ":input_MONO"],
                        capture_output=True, timeout=5).returncode == 0:
                    linked.add(port_id)
        except (OSError, subprocess.TimeoutExpired):
            pass
        # Quick while the music is starting, slow once it plays or doesn't come.
        if ours and linked.issuperset(ours):
            waited = 0
            time.sleep(1)
        else:
            waited += 1
            time.sleep(0.2 if waited < 50 else 1)


threading.Thread(target=keep_linked, daemon=True).start()

window = [0.5 - 0.5 * math.cos(2 * math.pi * i / (SIZE - 1)) for i in range(SIZE)]

# The samples are real, so they go two by two through a complex FFT of half the
# size, written as whole-list steps because those are what Python does fastest.
HALF = SIZE // 2
STAGES = HALF.bit_length() - 1
order = [int(format(i, "0%db" % STAGES)[::-1], 2) for i in range(HALF)]
twiddles = [[cmath.exp(-2j * math.pi * ((i >> s) << s) / HALF) for i in range(HALF // 2)]
            for s in range(STAGES)]
unpack = [cmath.exp(-2j * math.pi * k / SIZE) for k in range(HALF)]


def spectrum_of(samples):
    """Bins 0 to HALF - 1 of the FFT of SIZE real samples."""
    data = list(map(complex, samples[0::2], samples[1::2]))
    middle = HALF // 2
    for factors in twiddles:
        first, second = data[:middle], data[middle:]
        data[0::2] = [a + b for a, b in zip(first, second)]
        data[1::2] = [(a - b) * w for a, b, w in zip(first, second, factors)]
    data = [data[i] for i in order]
    mirror = [data[0]] + data[:0:-1]
    return [((z + m.conjugate()) - 1j * w * (z - m.conjugate())) / 2
            for z, m, w in zip(data, mirror, unpack)]


# Logarithmic bands, each at least one FFT bin wide.
edges = [max(1, int(LOW * (HIGH / LOW) ** (i / BANDS) * SIZE / RATE)) for i in range(BANDS + 1)]
for i in range(1, len(edges)):
    edges[i] = max(edges[i], edges[i - 1] + 1)

# The scale follows the loudest recent sound, so the meter still moves at a low
# volume; the floor keeps near-silence from being blown up to full height.
FLOOR_DB = 30.0
FALL_DB = 3.2        # per second
reference = FLOOR_DB

SILENCE = " ".join(["0"] * BANDS)
pipe = recorder.stdout.fileno()
recent = bytes(SIZE * 2)
odd = b""            # half a sample left over from a read
fresh = 0            # samples since the last frame
quiet = 0            # silent frames sent because no sound arrives

while True:
    # No sound arrives while the player is gone or loading: let the bars fall
    # instead of freezing, then just wait.
    if quiet < 50 and not select.select([pipe], [], [], 0.1 if quiet == 0 else 0.04)[0]:
        quiet += 1
        recent = bytes(SIZE * 2)
        fresh = 0
        line = SILENCE
    else:
        # Whatever is there, all at once: after a hiccup the meter shows the
        # newest sound instead of working through a backlog.
        raw = os.read(pipe, 65536)
        if not raw:
            break
        quiet = 0
        raw = odd + raw
        whole = len(raw) & ~1
        odd = raw[whole:]
        recent = (recent + raw[:whole])[-SIZE * 2:]
        fresh += whole // 2
        if fresh < HOP:
            continue
        reference = max(FLOOR_DB, reference - FALL_DB * fresh / RATE)
        fresh = 0
        pcm = array.array("h", recent)
        if not any(pcm):
            line = SILENCE
        else:
            spectrum = spectrum_of([a * b for a, b in zip(pcm, window)])
            levels = []
            for i in range(BANDS):
                power = max(map(abs, spectrum[edges[i]:edges[i + 1]])) / SIZE
                # Music loses energy towards the treble; tilt it back up a little.
                levels.append(20 * math.log10(power + 1e-9) + i * 1.1)
            reference = max(reference, max(levels))
            line = " ".join(str(max(0, min(100, int((db - reference + RANGE_DB) / RANGE_DB * 100))))
                            for db in levels)
    try:
        print(line, flush=True)
    except BrokenPipeError:
        break

stop()
