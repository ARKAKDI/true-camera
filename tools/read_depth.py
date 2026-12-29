#!/usr/bin/env python3
"""Read the raw depth (.tcd) that True Camera records. Needs numpy.

    python read_depth.py lidar_depth.tcd               # summary
    python read_depth.py lidar_depth.tcd --npz out.npz # all frames, metres, float16
"""
import argparse
import struct
import zlib

import numpy as np


def read(path):
    """Return (seconds, frames): N timestamps and an N x height x width array in metres.

    Frames keep the sensor's landscape orientation. No data is NaN or 0.
    """
    seconds, frames = [], []
    with open(path, "rb") as f:
        if f.read(8) != b"TCDEPTH1":
            raise ValueError(f"{path} is not a True Camera depth file")
        width, height = struct.unpack("<II", f.read(8))
        while len(head := f.read(12)) == 12:
            time, size = struct.unpack("<dI", head)
            body = f.read(size)
            if len(body) < size:
                break  # the recording was cut off
            seconds.append(time)
            frames.append(np.frombuffer(zlib.decompress(body, -15), "<f2").reshape(height, width))
    return np.array(seconds), np.array(frames).reshape(-1, height, width)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("file")
    parser.add_argument("--npz", help="save frames and timestamps here")
    args = parser.parse_args()
    seconds, frames = read(args.file)
    print(f"{len(frames)} frames, {frames.shape[2]}x{frames.shape[1]}, {seconds[-1] if len(seconds) else 0:.2f} s")
    valid = frames[np.isfinite(frames) & (frames > 0)]
    if valid.size:
        print(f"distance {valid.min():.2f} to {valid.max():.2f} m, {valid.size / frames.size:.0%} of pixels have data")
    if args.npz:
        np.savez_compressed(args.npz, seconds=seconds, depth=frames)
