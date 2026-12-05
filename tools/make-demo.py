"""Generate a deterministic 720p60 H.264 + PCM stream for replay and smoke tests."""
import itertools
import math
from pathlib import Path
import re
import struct
import subprocess
import sys

def packet(kind, pts, data):
    return struct.pack("<4sB3xIQ", b"LV01", kind, len(data), pts) + data

video = subprocess.check_output(["ffmpeg", "-v", "error", "-f", "lavfi", "-i",
    "testsrc2=size=1280x720:rate=60", "-frames:v", "120", "-c:v", "libx264",
    "-preset", "veryfast", "-tune", "zerolatency", "-crf", "20", "-threads", "2",
    "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709",
    "-x264-params", "aud=1:keyint=60:bframes=0", "-f", "h264", "-"])
nals = [n for n in re.split(b"\x00\x00(?:\x00)?\x01", video) if n]
frames, current = [], []
for nal in nals:
    if nal[0] & 31 == 9 and current:
        frames.append(current)
        current = []
    current.append(nal)
frames.append(current)
assert len(frames) == 120
with Path(sys.argv[1]).open("wb") as out:
    for i, frame in enumerate(frames):
        pts = i * 1000000 // 60
        sets = [n for n in frame if n[0] & 31 in (7, 8)]
        if sets:
            assert [n[0] & 31 for n in sets] == [7, 8]
            out.write(packet(1, pts, b"".join(struct.pack(">H", len(n))+n for n in sets)))
        data = b"".join(struct.pack(">I", len(n))+n for n in frame if n[0] & 31 in (1, 5, 6))
        out.write(packet(2, pts, data))
        samples = []
        for j in range(800):
            k = i * 800 + j
            # A quiet, enveloped pulse every second.
            phase = k % 48000
            amplitude = max(0, 1 - phase / 3600) * min(1, phase / 160)
            s = round(3000 * amplitude * math.sin(2 * math.pi * 440 * k / 48000))
            samples.extend([s, s])
        out.write(packet(3, pts, struct.pack("<1600h", *samples)))
