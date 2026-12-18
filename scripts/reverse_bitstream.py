#!/usr/bin/env python3
"""Convert a Quartus .rbf into the openFPGA .rbf_r the Analogue Pocket loads.

The Pocket expects the raw bitstream with the bit order of every byte reversed
(bit 0 <-> bit 7). Usage:

    reverse_bitstream.py input.rbf output.rbf_r
"""
import sys

def main():
    if len(sys.argv) != 3:
        sys.exit("usage: reverse_bitstream.py <input.rbf> <output.rbf_r>")
    src, dst = sys.argv[1], sys.argv[2]
    rev = bytes(int(f"{b:08b}"[::-1], 2) for b in range(256))  # per-byte bit reversal LUT
    with open(src, "rb") as f:
        data = f.read()
    with open(dst, "wb") as f:
        f.write(data.translate(rev))
    print(f"wrote {dst} ({len(data)} bytes, bit-reversed)")

if __name__ == "__main__":
    main()
