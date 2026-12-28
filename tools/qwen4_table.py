"""A made-up file with Qwen4's lookup table in another precision.

    python3 qwen4_table.py PART1 PART2 OUT f32|bf16|q8_0|q5_1 TOKEN SAID

The real ones take 15 to 41 GB. This one says it is as large, but holds only
the rows that some tokens look up; the rest are holes, which take no room (so
OUT must lie on a Linux disk, not under /mnt). TOKEN is the first token, SAID
the output of

    sbai-native-qwen4 PART1 PART2 --token=TOKEN 48 ...

With `f32` the rows are the very numbers of the model's own table, so with
`--table OUT` the same 48 tokens must come. The others are rounded again, as
the real files are. Needs numpy.
"""
import re, struct, sys
import numpy as np

NAME = "per_layer_token_embd.weight"
KINDS = {"f32": (0, 1, 4), "q5_1": (7, 32, 24), "q8_0": (8, 32, 34), "bf16": (30, 1, 2)}
IQ4_NL = np.array([-127, -104, -83, -65, -49, -35, -22, -10, 1, 13, 25, 38, 53, 69, 89, 113], np.float32)
SIZES = {0: "B", 1: "b", 2: "H", 3: "h", 4: "I", 5: "i", 6: "f", 7: "?", 10: "Q", 11: "q", 12: "d"}


class Header:
    def __init__(s, path):
        s.f = open(path, "rb")
        magic, _, tensors, keys = struct.unpack("<4sIQQ", s.f.read(24))
        assert magic == b"GGUF", path
        one = lambda c: struct.unpack("<" + c, s.f.read(struct.calcsize("<" + c)))[0]
        text = lambda: s.f.read(one("Q"))

        def value(kind):
            if kind == 8:
                return text()
            if kind != 9:
                return one(SIZES[kind])
            kind, n = one("I"), one("Q")
            if kind == 8:
                return [text() for _ in range(n)]
            return list(struct.unpack("<%d%s" % (n, SIZES[kind]), s.f.read(n * struct.calcsize(SIZES[kind]))))
        s.keys = {}
        for _ in range(keys):
            name = text().decode()
            s.keys[name] = value(one("I"))
        s.tensors = {}
        for _ in range(tensors):
            name = text().decode()
            dims = [one("Q") for _ in range(one("I"))]
            s.tensors[name] = (dims, one("I"), one("Q"))
        s.data = -(-s.f.tell() // 32) * 32


def rows_of(k, tokens):
    """The rows that each token looks up: 8 by the word before it, 8 by two."""
    get = lambda x: k["qwen4exp.ple." + x]
    end, (a, b, c), cut = get("eos_token_id"), get("layer_multipliers"), (1 << 64) - 1
    for i, token in enumerate(tokens):
        last = tokens[i - 1] if i > 0 else end
        older = end if last == end or i < 2 else tokens[i - 2]
        pair = token * a & cut ^ last * b & cut
        for j in range(16):
            yield (pair ^ (older * c & cut if j > 7 else 0)) % get("head_vocab_sizes")[j] + get("head_offsets")[j]


def packed(kind, x):
    half = lambda v: np.float32(np.float16(v))
    if kind == "f32":
        return x.astype("<f4").tobytes()
    if kind == "bf16":
        return ((x.astype("<f4").view("<u4") + 0x7FFF + (x.view("<u4") >> 16 & 1)) >> 16).astype("<u2").tobytes()
    out = b""
    for v in x.reshape(-1, 32):
        if kind == "q8_0":
            scale = half(np.abs(v).max() / 127)
            q = np.rint(v / scale) if scale else v * 0
            out += np.float16(scale).tobytes() + np.clip(q, -127, 127).astype("i1").tobytes()
        else:
            least, scale = half(v.min()), half((v.max() - v.min()) / 31)
            q = np.clip(np.rint((v - least) / scale), 0, 31).astype(int) if scale else np.zeros(32, int)
            high = sum(int(b) << i for i, b in enumerate(q >> 4))
            out += np.float16(scale).tobytes() + np.float16(least).tobytes() + struct.pack("<I", high) + (q[:16] & 15 | (q[16:] & 15) << 4).astype("u1").tobytes()
    return out


def main(first, second, to, kind, token, said):
    model, table = Header(first), Header(second)
    (width, rows), was, at = table.tensors[NAME]
    assert (width, was) == (128, 20), "the model's own table is not IQ4_NL"
    tokens = [int(token)] + [int(x) for x in re.findall(rb"^token \d+: (\d+) ", open(said, "rb").read(), re.M)]
    assert len(tokens) > 8, "no tokens in " + said
    number, many, size = KINDS[kind]
    each = width // many * size
    s = lambda x: struct.pack("<Q", len(x)) + x.encode()
    # As the real ones: they count themselves as whole.
    head = b"GGUF" + struct.pack("<IQQ", 3, 1, 3) + s("split.no") + struct.pack("<IH", 2, 0) + s("split.count") + struct.pack("<IH", 2, 1)
    head += s("split.tensors.count") + struct.pack("<Ii", 5, 882) + s(NAME) + struct.pack("<IQQIQ", 2, width, rows, number, 0)
    head += b"\0" * (-len(head) % 32)
    wanted = sorted(set(rows_of(model.keys, tokens)))
    assert wanted[-1] < rows
    with open(to, "xb") as f:
        f.truncate(len(head) + rows * each)
        f.write(head)
        for row in wanted:
            table.f.seek(table.data + at + row * 72)
            raw = np.frombuffer(table.f.read(72), np.uint8).reshape(4, 18)
            scale = raw[:, :2].copy().view("<f2").astype(np.float32)
            x = (scale * IQ4_NL[np.concatenate([raw[:, 2:] & 15, raw[:, 2:] >> 4], 1)]).astype(np.float32).reshape(-1)
            f.seek(len(head) + row * each)
            f.write(packed(kind, x))
    print("%s: %d rows for %d tokens" % (to, len(wanted), len(tokens)))


if __name__ == "__main__":
    if len(sys.argv) != 7 or sys.argv[4] not in KINDS:
        sys.exit(__doc__)
    main(*sys.argv[1:])
