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
import signal
import subprocess
import sys
import threading
import time

RATE = 22050
SIZE = 1024          # about 21 frames a second
BANDS = 24
LOW, HIGH = 60.0, 8000.0
RANGE_DB = 36.0

player = sys.argv[1]
node = "%s-meter-%d" % (player, os.getpid())


def die_with_parent():
    ctypes.CDLL(None).prctl(1, signal.SIGKILL)  # PR_SET_PDEATHSIG


recorder = subprocess.Popen(
    ["pw-record", "--target", "0", "--rate", str(RATE), "--channels", "1",
     "--format", "s16", "--raw",
     "-P", '{ node.name = "%s", node.autoconnect = false }' % node, "-"],
    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, preexec_fn=die_with_parent)


def stop(*_):
    recorder.kill()
    os._exit(0)


signal.signal(signal.SIGTERM, stop)
signal.signal(signal.SIGINT, stop)


def keep_linked():
    # The player gets new ports every time the music restarts.
    while recorder.poll() is None:
        try:
            ports = subprocess.run(["pw-link", "-o"], capture_output=True, text=True,
                                   timeout=5).stdout.split("\n")
            for port in ports:
                if port.startswith(player + ":"):
                    # Fails harmlessly when the link is already there.
                    subprocess.run(["pw-link", port, node + ":input_MONO"],
                                   capture_output=True, timeout=5)
        except (OSError, subprocess.TimeoutExpired):
            pass
        time.sleep(1)


threading.Thread(target=keep_linked, daemon=True).start()

window = [0.5 - 0.5 * math.cos(2 * math.pi * i / (SIZE - 1)) for i in range(SIZE)]
bits = SIZE.bit_length() - 1
order = [int(format(i, "0%db" % bits)[::-1], 2) for i in range(SIZE)]
twiddles = [cmath.exp(-2j * math.pi * i / SIZE) for i in range(SIZE // 2)]


def fft(samples):
    data = [samples[i] for i in order]
    half = 1
    while half < SIZE:
        step = SIZE // (half * 2)
        for start in range(0, SIZE, half * 2):
            for k in range(half):
                a = data[start + k]
                b = data[start + k + half] * twiddles[k * step]
                data[start + k] = a + b
                data[start + k + half] = a - b
        half *= 2
    return data


# Logarithmic bands, each at least one FFT bin wide.
edges = [max(1, int(LOW * (HIGH / LOW) ** (i / BANDS) * SIZE / RATE)) for i in range(BANDS + 1)]
for i in range(1, len(edges)):
    edges[i] = max(edges[i], edges[i - 1] + 1)

# The scale follows the loudest recent sound, so the meter still moves at a low
# volume; the floor keeps near-silence from being blown up to full height.
FLOOR_DB = 30.0
reference = FLOOR_DB

while True:
    raw = recorder.stdout.read(SIZE * 2)
    if len(raw) < SIZE * 2:
        break
    pcm = array.array("h", raw)
    spectrum = fft([pcm[i] * window[i] for i in range(SIZE)])
    levels = []
    for i in range(BANDS):
        power = max(abs(spectrum[k]) for k in range(edges[i], edges[i + 1])) / SIZE
        # Music loses energy towards the treble; tilt it back up a little.
        levels.append(20 * math.log10(power + 1e-9) + i * 1.1)
    reference = max(FLOOR_DB, reference - 0.15, max(levels))
    try:
        print(" ".join(str(max(0, min(100, int((db - reference + RANGE_DB) / RANGE_DB * 100))))
                       for db in levels), flush=True)
    except BrokenPipeError:
        break

stop()
