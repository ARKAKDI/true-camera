#!/usr/bin/env python3
"""Read the raw depth (.tcd) that True Camera records. Needs numpy.

    python read_depth.py lidar_depth.tcd               # summary
    python read_depth.py lidar_depth.tcd --npz out.npz # all frames, metres, float16
"""
import argparse
import struct
import zlib

import numpy as np


def iter_frames(path):
    """Yield (seconds, height x width array in metres) for every frame.

    Frames keep the sensor's landscape orientation. No data is NaN or 0.
    """
    with open(path, "rb") as f:
        header = f.read(16)
        if len(header) < 16 or header[:8] != b"TCDEPTH1":
            raise ValueError(f"{path} is not a True Camera depth file")
        width, height = struct.unpack("<II", header[8:])
        while len(head := f.read(12)) == 12:
            seconds, size = struct.unpack("<dI", head)
            body = f.read(size)
            if len(body) < size:
                break  # the recording was cut off
            yield seconds, np.frombuffer(zlib.decompress(body, -15), "<f2").reshape(height, width)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("file")
    parser.add_argument("--npz", help="save frames and timestamps here (needs memory for the whole take)")
    args = parser.parse_args()

    times, kept, shape = [], [], None
    near, far, valid, total = np.inf, 0.0, 0, 0
    for seconds, frame in iter_frames(args.file):
        times.append(seconds)
        shape = frame.shape
        good = frame[np.isfinite(frame) & (frame > 0)]
        total += frame.size
        valid += good.size
        if good.size:
            near, far = min(near, good.min()), max(far, good.max())
        if args.npz:
            kept.append(frame)
    if not times:
        print("no frames")
        return
    print(f"{len(times)} frames, {shape[1]}x{shape[0]}, {times[-1]:.2f} s")
    if valid:
        print(f"distance {near:.2f} to {far:.2f} m, {valid / total:.0%} of pixels have data")
    if args.npz:
        np.savez_compressed(args.npz, seconds=np.array(times), depth=np.stack(kept))


if __name__ == "__main__":
    main()
