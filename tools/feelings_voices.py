#!/usr/bin/env python3
"""Puts the ready voices of ZONOS3-Mini into the one small file that
sound_engine carries, src/sound/feelings/voices.safetensors:

    python tools/feelings_voices.py FOLDER [OUT]

FOLDER holds voices/*.safetensors of Zyphra/ZONOS3-Mini-transformers, commit
3f582bf74827c543628ce893a8d62b09567cafc4 (Apache-2.0). Of each only the 192
numbers of the voice are taken; the spoken sample beside them is not used.
"""
import json
import pathlib
import struct
import sys

WIDE = 192


def voice(path):
    data = path.read_bytes()
    n = struct.unpack("<Q", data[:8])[0]
    about = json.loads(data[8 : 8 + n])["embedding"]
    if about["dtype"] != "F32" or about["shape"] != [WIDE]:
        raise SystemExit(f"{path}: not a voice")
    a, b = about["data_offsets"]
    return data[8 + n + a : 8 + n + b]


def main():
    if len(sys.argv) not in (2, 3):
        raise SystemExit(__doc__)
    files = sorted(pathlib.Path(sys.argv[1]).glob("*.safetensors"))
    out = pathlib.Path(sys.argv[2]) if len(sys.argv) == 3 else pathlib.Path(__file__).parent.parent / "src/sound/feelings/voices.safetensors"
    head = {"__metadata__": {"from": "Zyphra/ZONOS3-Mini-transformers, voices", "license": "Apache-2.0"}}
    body = b""
    for f in files:
        x = voice(f)
        head[f.stem] = {"dtype": "F32", "shape": [WIDE], "data_offsets": [len(body), len(body) + len(x)]}
        body += x
    text = json.dumps(head, separators=(",", ":")).encode()
    text += b" " * (-len(text) % 8)
    out.write_bytes(struct.pack("<Q", len(text)) + text + body)
    print(f"{out}: {len(files)} voices")


main()
