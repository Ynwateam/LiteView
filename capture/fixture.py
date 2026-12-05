"""Generate bounded USB test streams and decode the packets our Switch code emits."""
import argparse
import json
from pathlib import Path
import struct
import subprocess

PROFILES = [
    (1280, 720, 20, "720p.h264"),
    (1600, 900, 24, "900p.h264"),
    (1920, 1080, 30, "1080p.h264"),
    (1920, 1080, 40, "1080p40.h264"),
]
FRAMES = 180
HEADER = struct.Struct("<4sB3xIQ")


def generate(root):
    root.mkdir(exist_ok=True, parents=True)
    for width, height, mbps, filename in PROFILES:
        rate = f"{mbps}M"
        buf = f"{max(4, mbps // 4)}M"
        subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y",
            "-f", "lavfi", "-i", f"testsrc2=size={width}x{height}:rate=60",
            "-frames:v", str(FRAMES), "-pix_fmt", "yuv420p",
            "-color_range", "tv", "-colorspace", "bt709", "-color_primaries", "bt709",
            "-color_trc", "bt709", "-c:v", "libx264", "-preset", "veryfast",
            "-tune", "zerolatency", "-profile:v", "high", "-level:v", "4.2",
            "-b:v", rate, "-minrate", rate, "-maxrate", rate, "-bufsize", buf,
            "-x264-params", "aud=1:nal-hrd=cbr:keyint=60:min-keyint=60:scenecut=0:bframes=0",
            "-f", "h264", str(root / filename)], check=True)


def units(data, width):
    cursor = 0
    while cursor < len(data):
        assert len(data) - cursor >= width
        length = int.from_bytes(data[cursor:cursor + width], "big")
        cursor += width
        assert 0 < length <= len(data) - cursor
        yield data[cursor:cursor + length]
        cursor += length


def decoded_hashes(input_data):
    result = subprocess.run(["ffmpeg", "-v", "error", "-xerror", "-f", "h264",
        "-i", "pipe:0", "-f", "framehash", "pipe:1"],
        input=input_data, capture_output=True, check=True)
    return [line.rsplit(b",", 1)[-1].strip()
            for line in result.stdout.splitlines() if line.startswith(b"0,")]


def verify(root, mux):
    for width, height, mbps, filename in PROFILES:
        fixture = root / filename
        wire = subprocess.check_output([mux, fixture])
        video = bytearray()
        frames = idrs = cursor = 0
        config = False
        while cursor < len(wire):
            magic, kind, size, pts = HEADER.unpack_from(wire, cursor)
            assert magic == b"LV01" and 0 < size <= len(wire) - cursor - HEADER.size
            assert pts == frames * 1_000_000 // 60
            cursor += HEADER.size
            payload = wire[cursor:cursor + size]
            cursor += size
            if kind == 1:
                assert not config
                nals = list(units(payload, 2))
                assert [n[0] & 31 for n in nals] == [7, 8]
                config = True
            else:
                assert kind == 2
                nals = list(units(payload, 4))
                has_idr = any(n[0] & 31 == 5 for n in nals)
                assert has_idr == config
                idrs += has_idr
                frames += 1
                config = False
            for nal in nals:
                video += b"\0\0\0\1" + nal
        assert frames == FRAMES and idrs == 3 and not config
        rate = len(wire) * 8 / (frames / 60) / 1e6
        assert mbps * 0.90 <= rate <= mbps * 1.03, (mbps, rate)
        meta = json.loads(subprocess.check_output(["ffprobe", "-v", "error", "-f", "h264",
            "-show_entries", "stream=width,height,has_b_frames", "-of", "json",
            "-i", "pipe:0"], input=video))["streams"][0]
        assert meta == {"width": width, "height": height, "has_b_frames": 0}, meta
        hashes = decoded_hashes(video)
        assert len(hashes) == frames and hashes == decoded_hashes(fixture.read_bytes())
        decoded = len(hashes)
        print(f"{width}x{height}  {decoded} frames  60/1  {rate:.2f} Mbit/s  {idrs} IDRs  no B-frames")


parser = argparse.ArgumentParser()
parser.add_argument("command", choices=["generate", "verify"])
parser.add_argument("directory", type=Path)
parser.add_argument("mux", nargs="?", type=Path)
args = parser.parse_args()
if args.command == "generate":
    generate(args.directory)
else:
    if args.mux is None:
        parser.error("verify requires the fixture muxer")
    verify(args.directory, args.mux)
