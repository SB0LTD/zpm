#!/usr/bin/env python3
"""Refuse an SB0X image with an unresolved call.

Sig 0.6.9's SB0 linker resolves a missing extern to a `bl` whose target is
absolute address 0 (no link error; the image loads at IMAGE_BASE 0x400000).
This scans every `bl` (0x94000000 | imm26) in executable segments, which
also hold read-only data (so arbitrary targets are not evidence), and fails
on any call to absolute 0 or to itself. It also requires an `svc #0`.
"""
import struct
import sys

IMAGE_BASE = 0x400000


def main(path):
    data = open(path, "rb").read()
    if data[:4] != b"SB0X":
        print("not an SB0X image")
        return 1
    count = struct.unpack_from("<H", data, 16)[0]
    segments = []
    for i in range(count):
        offset, vaddr, size, mem, flags = struct.unpack_from("<QQQQI", data, 64 + 40 * i)
        segments.append((offset, vaddr, size, mem, flags))
    bad = []
    calls = svc = 0
    for offset, vaddr, size, _, flags in segments:
        if not flags & 4:
            continue
        words = struct.unpack_from("<%dI" % (size // 4), data, offset)
        for k, word in enumerate(words):
            if word == 0xD4000001:
                svc += 1
            if word >> 26 != 0x25:
                continue
            calls += 1
            imm = word & 0x3FFFFFF
            if imm & 0x2000000:
                imm -= 0x4000000
            pc = vaddr + 4 * k
            target = pc + 4 * imm
            if target + IMAGE_BASE == 0 or target == pc:
                bad.append((pc, target + IMAGE_BASE))
    print(f"{path}: {calls} bl words, {len(bad)} unresolved (absolute 0 or self), {svc} svc #0")
    for pc, target in bad[:20]:
        print(f"  bl at image+0x{pc:x} -> absolute 0x{target:x}")
    return 1 if bad or not svc else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
