#!/usr/bin/env python3
"""Measure an LV01 capture using the decoded H.264 frames and source timestamps."""
import argparse
import re
import struct
import subprocess
import tempfile


HEADER = struct.Struct("<4sB3xIQ")


def packets(stream):
    while header := stream.read(HEADER.size):
        if len(header) != HEADER.size:
            raise ValueError("Incomplete LV01 header")
        magic, kind, size, pts = HEADER.unpack(header)
        if magic != b"LV01" or not 1 <= kind <= 5 or not 0 < size <= 8 * 1024 * 1024:
            raise ValueError("Invalid LV01 packet")
        data = stream.read(size)
        if len(data) != size:
            raise ValueError("Incomplete LV01 payload")
        yield kind, pts, data


def annex_b(packet, field_size):
    offset = 0
    result = bytearray()
    while offset < len(packet):
        if offset + field_size > len(packet):
            raise ValueError("Incomplete NAL length")
        size = int.from_bytes(packet[offset:offset + field_size], byteorder="big")
        offset += field_size
        if not size or offset + size > len(packet):
            raise ValueError("Invalid NAL length")
        result.extend(b"\0\0\0\1")
        result.extend(packet[offset:offset + size])
        offset += size
    return result


def measure(path):
    formats = set()
    dates = []
    encoded_bytes = 0
    jpeg = 0
    with open(path, "rb") as source, tempfile.TemporaryFile() as raw:
        for kind, pts, data in packets(source):
            if kind == 1:
                formats.add(data)
                raw.write(annex_b(data, 2))
            elif kind == 2:
                dates.append(pts)
                encoded_bytes += len(data)
                raw.write(annex_b(data, 4))
            elif kind == 5:
                jpeg += 1
        if len(dates) < 2 or not formats:
            raise ValueError("Need H.264 configuration and at least two video packets")
        if len(formats) != 1:
            raise ValueError("Capture contains a video configuration change")
        if any(following <= previous for previous, following in zip(dates, dates[1:])):
            raise ValueError("Video timestamps are not increasing")
        raw.seek(0)
        result = subprocess.run(
            ["ffmpeg", "-v", "error", "-f", "h264", "-i", "pipe:0",
             "-map", "0:v:0", "-fps_mode", "passthrough", "-f", "framehash", "-hash", "sha256", "pipe:1"],
            stdin=raw, capture_output=True, text=True, check=True,
        )
    dimensions = re.search(r"^#dimensions 0: (\d+x\d+)$", result.stdout, re.MULTILINE)
    if not dimensions:
        raise ValueError("FFmpeg did not report decoded dimensions")
    hashes = [line.rsplit(",", 1)[-1].strip()
              for line in result.stdout.splitlines() if line and not line.startswith("#")]
    nominal_duration = (dates[-1] - dates[0]) * len(dates) / (len(dates) - 1) / 1e6
    print(f"H.264 {dimensions[1]}, {nominal_duration:.3f} s, "
          f"{len(dates) / nominal_duration:.2f} FPS, "
          f"{8 * encoded_bytes / nominal_duration / 1e6:.2f} Mbit/s payload")
    same = sum(right == left for left, right in zip(hashes, hashes[1:]))
    print(f"Access units {len(dates)}, decoded {len(hashes)}, distinct decoded images {len(set(hashes))}, "
          f"consecutive identical images {same}, JPEG packets {jpeg}")
    if result.stderr:
        print(result.stderr, end="")
    return 0 if len(hashes) == len(dates) and not result.stderr else 1


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("capture")
    arguments = parser.parse_args()
    try:
        raise SystemExit(measure(arguments.capture))
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        raise SystemExit(str(error))
