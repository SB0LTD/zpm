"""Puts NVIDIA's 4-bit floating point into a model file, for our servers.

    decoder_four.py IN.gguf NVFP4-FOLDER OUT.gguf

Cards of the GeForce RTX 50 series do twice as many products of 4-bit floating
point as of whole numbers. Muse Glimmer 1.5 is published in both: as GGUF, with
whole numbers, and as safetensors of NVFP4, whose forward parts were trained to
take their rows in 4 bits too. OUT.gguf is IN.gguf with the matrices of the
forward parts (gate, up and down of each layer) from that folder; what reads
halves there, as attention does, stays as it is in IN.gguf. Both hold the same
model: their matrices differ by what rounding does, which is looked at here
before anything is written.

Such a matrix has a type of our own, 1004 (see src/core/export/quantize.sig),
and its scale stands beside it as `blk.N.ffn_up.scale`. Needs numpy.
"""
import glob, json, mmap, os, re, struct, sys
import numpy as np

NVFP4, F32, Q4_K = 1004, 0, 12
PARTS = {"ffn_gate": "mlp.gate_proj", "ffn_up": "mlp.up_proj", "ffn_down": "mlp.down_proj"}
NUMBERS = np.array([0, 0.5, 1, 1.5, 2, 3, 4, 6, -0.0, -0.5, -1, -1.5, -2, -3, -4, -6], np.float32)


class Gguf:
    """The header as it is, and where each tensor lies."""

    def __init__(s, path):
        s.map = np.memmap(path, np.uint8, "r")
        s.at = 0
        magic, version, tensors, pairs = s.take("<4sIQQ")
        if magic != b"GGUF" or version != 3:
            sys.exit("%s is no GGUF file of version 3" % path)
        s.align = 32
        for _ in range(pairs):
            name = s.text()
            value = s.value(s.take("<I")[0])
            if name == "general.alignment":
                s.align = value
        s.pairs, s.head = pairs, bytes(s.map[24:s.at])
        s.tensors = []
        for _ in range(tensors):
            name = s.text()
            shape = [s.take("<Q")[0] for _ in range(s.take("<I")[0])]
            kind, offset = s.take("<IQ")
            s.tensors.append([name, shape, kind, offset])
        s.data = (s.at + s.align - 1) // s.align * s.align
        ends = sorted(t[3] for t in s.tensors) + [len(s.map) - s.data]
        s.end = {a: b for a, b in zip(ends, ends[1:])}

    def take(s, form):
        size = struct.calcsize(form)
        s.at += size
        return struct.unpack(form, s.map[s.at - size:s.at].tobytes())

    def text(s):
        size = s.take("<Q")[0]
        s.at += size
        return s.map[s.at - size:s.at].tobytes().decode("utf8")

    def value(s, kind):
        if kind == 8:
            return s.text()
        if kind == 9:
            each, count = s.take("<IQ")
            if each == 8:
                for _ in range(count):
                    s.text()
            else:
                s.at += count * struct.calcsize(FORMS[each])
            return None
        return s.take("<" + FORMS[kind])[0]

    def bytes(s, tensor):
        return s.map[s.data + tensor[3]:s.data + s.end[tensor[3]]]


FORMS = {0: "B", 1: "b", 2: "H", 3: "h", 4: "I", 5: "i", 6: "f", 7: "?", 10: "Q", 11: "q", 12: "d"}


class Folder:
    def __init__(s, path):
        s.found = {}
        for name in sorted(glob.glob(os.path.join(path, "*.safetensors"))):
            data = np.memmap(name, np.uint8, "r")
            size = int(data[:8].view("<u8")[0])
            for key, what in json.loads(data[8:8 + size].tobytes()).items():
                if key != "__metadata__":
                    a, b = what["data_offsets"]
                    s.found[key] = (data[8 + size + a:8 + size + b], what["shape"], what["dtype"])

    def matrix(s, layer, part):
        """Rows of numbers, rows of scales, and the scale of all."""
        name = "model.language_model.layers.%d.%s." % (layer, part)
        numbers, shape, kind = s.found[name + "weight"]
        scales, its, scale_kind = s.found[name + "weight_scale"]
        if kind != "U8" or scale_kind != "F8_E4M3" or its != [shape[0], shape[1] // 8]:
            sys.exit(name + "weight is not stored as NVFP4")
        all_of_it = float(s.found[name + "weight_scale_2"][0].view("<f4")[0])
        return numbers.reshape(shape), scales.reshape(its), all_of_it


def scale(code):
    exponent, part = (code >> 3) & 15, (code & 7).astype(np.float32)
    return np.where(exponent == 0, part / 512, (1 + part / 8) * np.exp2(exponent.astype(np.float32) - 7))


def opened(numbers, scales, by):
    both = np.stack([numbers & 15, numbers >> 4], 2).reshape(len(numbers), -1)
    return NUMBERS[both] * np.repeat(scale(scales), 16, 1) * by


def opened_q4_k(rows, width):
    b = rows.reshape(-1, 144)
    step, less = (b[:, i:i + 2].copy().view("<f2").astype(np.float32) for i in (0, 2))
    low, high = b[:, 4:16].reshape(-1, 3, 4)[:, 0], b[:, 4:16].reshape(-1, 3, 4)[:, 1]
    both = b[:, 12:16]
    scales = np.concatenate([low & 63, (both & 15) | ((low >> 6) << 4)], 1).astype(np.float32)
    lesses = np.concatenate([high & 63, (both >> 4) | ((high >> 6) << 4)], 1).astype(np.float32)
    q = b[:, 16:].reshape(-1, 4, 32)
    q = np.concatenate([q & 15, q >> 4], 2).reshape(-1, 8, 32)
    return ((q * scales[:, :, None] * step[:, None]) - lesses[:, :, None] * less[:, None]).reshape(-1, width)


def main():
    if len(sys.argv) != 4:
        sys.exit(__doc__)
    g, folder = Gguf(sys.argv[1]), Folder(sys.argv[2])
    new, offset = [], 0

    def add(name, shape, kind, size, write):
        nonlocal offset
        new.append((name, shape, kind, offset, size, write))
        offset += (size + g.align - 1) // g.align * g.align

    for t in g.tensors:
        name, shape, kind, _ = t
        found = re.fullmatch(r"blk\.(\d+)\.(ffn_gate|ffn_up|ffn_down)\.weight", name)
        if not found:
            data = g.bytes(t)
            add(name, shape, kind, len(data), lambda out, data=data: data.tofile(out))
            continue
        layer, part = int(found[1]), found[2]
        numbers, scales, by = folder.matrix(layer, PARTS[part])
        width, rows = shape
        if numbers.shape != (rows, width // 2) or width % 256:
            sys.exit("%s has another shape there" % name)
        if kind == Q4_K:
            # Rounding sets them apart, by about a seventh; another model, or
            # rows in another order, would be nothing alike.
            a = opened_q4_k(g.bytes(t)[:64 * width // 256 * 144], width)
            b = opened(numbers[:64], scales[:64], by)
            apart = float(np.linalg.norm(a - b) / np.linalg.norm(b))
            if apart > 0.25:
                sys.exit("%s is %.2f apart from what the folder has: not the same model" % (name, apart))

        def write(out, numbers=numbers, scales=scales):
            a = np.asarray(numbers).reshape(-1, 128)
            b = np.asarray(scales).reshape(-1, 16)
            np.concatenate([a, b], 1).tofile(out)
        add(name, shape, NVFP4, rows * width // 256 * 144, write)
        add(name[:-len("weight")] + "scale", [1], F32, 4, lambda out, by=by: out.write(struct.pack("<f", by)))

    with open(sys.argv[3], "wb") as out:
        out.write(struct.pack("<4sIQQ", b"GGUF", 3, len(new), g.pairs) + g.head)
        for name, shape, kind, at, _, _ in new:
            raw = name.encode()
            out.write(struct.pack("<Q", len(raw)) + raw + struct.pack("<I%dQIQ" % len(shape), len(shape), *shape, kind, at))
        base = (out.tell() + g.align - 1) // g.align * g.align
        for name, _, _, at, size, write in new:
            out.write(b"\0" * (base + at - out.tell()))
            write(out)
            out.flush()
            out.seek(0, 2)
            if out.tell() != base + at + size:
                sys.exit("%s has another length than it should" % name)
    print("%d matrices of NVFP4, %.2f GB" % (sum(t[2] == NVFP4 for t in new), os.path.getsize(sys.argv[3]) / 1e9))


main()
