#!/usr/bin/env python3
"""Independent FIR reference for test_engine.cpp T2 (pure stdlib).

Usage:
    python3 reference_fir.py <input.bin> <fir.f32> <expected.bin>

<input.bin> and <expected.bin> are interleaved float32 stereo (L,R,L,R,...).
<fir.f32> is float32[2][2048] (left taps, then right taps).

Convolution definition (causal, matches XYDSP's vDSP_conv layout where
C[n] = sum_p A[n+p] * F[p] with the filter read backwards, i.e. h[0]
multiplies the current sample):

    y[n] = sum_{j=0}^{2047} h[j] * x[n-j],   x[k] = 0 for k < 0

Accumulation is in Python float (IEEE double), taps in ascending j order,
then each output is rounded to float32. This is deliberately a separate,
naive implementation from the C++ engine; agreement within 1e-6 (in fact
~1e-12) cross-validates tap orientation, channel order and history carry.

numpy is not required (and was not available on the build machine), so this
uses only struct/array. 512 frames x 2048 taps runs in a few seconds.
"""

import struct
import sys
from operator import mul

TAPS = 2048


def read_interleaved(path):
    with open(path, "rb") as f:
        data = f.read()
    if len(data) % 8 != 0:
        raise SystemExit(f"{path}: size {len(data)} is not a multiple of 8 (stereo f32)")
    flat = struct.unpack(f"<{len(data) // 4}f", data)
    left = list(flat[0::2])
    right = list(flat[1::2])
    return left, right


def read_fir(path):
    with open(path, "rb") as f:
        data = f.read()
    if len(data) != 2 * TAPS * 4:
        raise SystemExit(f"{path}: expected {2 * TAPS * 4} bytes, got {len(data)}")
    vals = struct.unpack(f"<{2 * TAPS}f", data)
    return list(vals[:TAPS]), list(vals[TAPS:])


def convolve(x, h):
    n = len(x)
    # history[i] conceptually: padded[i] = x[i - (TAPS-1)] for i in [0, n+TAPS-1)
    padded = [0.0] * (TAPS - 1) + x
    out = [0.0] * n
    for i in range(n):
        # Segment in tap order: x[i], x[i-1], ..., x[i-2047].
        # padded[k + (TAPS-1)] == x[k], so padded[i : i+TAPS] ascending is
        # x[i-(TAPS-1)] .. x[i]; reversing gives tap order j = 0..2047.
        seg = padded[i : i + TAPS][::-1]
        out[i] = sum(map(mul, h, seg))
    return out


def main(argv):
    if len(argv) != 4:
        raise SystemExit("usage: reference_fir.py <input.bin> <fir.f32> <expected.bin>")
    in_path, fir_path, out_path = argv[1], argv[2], argv[3]
    left, right = read_interleaved(in_path)
    hl, hr = read_fir(fir_path)
    yl = convolve(left, hl)
    yr = convolve(right, hr)
    interleaved = []
    for a, b in zip(yl, yr):
        interleaved.append(a)
        interleaved.append(b)
    with open(out_path, "wb") as f:
        f.write(struct.pack(f"<{len(interleaved)}f", *interleaved))
    print(f"reference_fir: {len(left)} frames -> {out_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
