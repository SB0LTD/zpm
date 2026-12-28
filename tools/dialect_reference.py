"""Numbers to compare the engine for Arabic dialects with, made with numpy
alone from the model's own files:

    python -I tools/dialect_reference.py MODEL_FOLDER OUT_FOLDER [NAME [NUMBER]]

It needs Python 3.10 or later and numpy, about 3 GB of memory and some
minutes. MODEL_FOLDER holds MSA.safetensors and MSA.txt
(Specialized/MSA/model_200000.safetensors and vocab.txt of
SWivid/Habibi-TTS) and vocos.bin (pytorch_model.bin of
charactr/vocos-mel-24khz). NAME takes other files than MSA: EGY, SAU ..., or
ALL (Unified/model_200000.safetensors and vocab.txt), which is told the dialect
by its NUMBER from 0 to 12 (dialect_id_map in Habibi-TTS, MIT, utils.py).

The way of the calculation follows F5-TTS (MIT, Yushen CHEN: dit.py,
modules.py, cfm.py, utils_infer.py) and Vocos (MIT, Charactr Inc.: models.py,
modules.py, heads.py, feature_extractors.py). Written anew here, in 32-bit
numbers. Nothing in the files is run: the table of names is read with a
reader that knows only what a list of tensors needs. What goes in is saved
too ("in_...")."""
import json, math, os, pickle, struct, sys, zipfile
import numpy as np

folder, out = sys.argv[1:3]
name = sys.argv[3] if len(sys.argv) > 3 else "MSA"
number = int(sys.argv[4]) if len(sys.argv) > 4 else 0
assert 0 <= number <= 12
os.makedirs(out, exist_ok=True)
F = np.float32
random = np.random.default_rng(5)
# The same as in src/sound/dialect_check.sig.
words = "مرحبا بكم. كيف الحال؟ abc é"

def save(name, x):
    x = np.ascontiguousarray(x, F)
    assert np.isfinite(x).all(), name
    x.tofile(os.path.join(out, name + ".f32"))
    print(name, x.shape, "length %.4f" % float(np.sqrt((x.astype(np.float64) ** 2).sum())), flush=True)
    return x

# ── The files ──────────────────────────────────────────────────────────────
class Table(dict): """An ordered table; it may carry notes of its own."""
class Names(pickle.Unpickler):
    """Knows tensors and tables, and nothing else."""
    kinds = {"FloatStorage": "<f4", "HalfStorage": "<f2", "LongStorage": "<i8"}
    def find_class(self, module, name):
        if (module, name) == ("collections", "OrderedDict"): return Table
        if (module, name) == ("torch._utils", "_rebuild_tensor_v2"): return lambda storage, first, shape, steps, *_: (storage, first, shape, steps)
        if module == "torch" and name in self.kinds: return self.kinds[name]
        raise pickle.UnpicklingError(f"{module}.{name} is not known here")
    def persistent_load(self, key): return key[1], key[2]
class Torch:
    def __init__(self, name):
        path = os.path.join(folder, name)
        self.raw = np.memmap(path, np.uint8, "r")
        self.at = {}
        with zipfile.ZipFile(path) as z:
            for i in z.infolist():
                assert i.compress_type == 0
                a, b = struct.unpack("<HH", bytes(self.raw[i.header_offset + 26:i.header_offset + 30]))
                self.at[i.filename.split("/", 1)[1]] = i.header_offset + 30 + a + b
            table = next(n for n in z.namelist() if n.endswith("/data.pkl"))
            with z.open(table) as f: self.all = Names(f).load()
        self.all = self.all.get("state_dict", self.all)
    def __call__(self, name):
        (kind, key), first, shape, steps = self.all[name]
        n, want = 1, []
        for k in shape[::-1]: want.insert(0, n); n *= k
        assert all(a == b or k == 1 for a, b, k in zip(steps, want, shape)), name
        size = np.dtype(kind).itemsize
        at = self.at["data/" + key] + first * size
        return np.array(self.raw[at:at + n * size]).view(kind).astype(F).reshape(shape)
class Safe:
    def __init__(self, name, top):
        self.top = top
        self.raw = np.memmap(os.path.join(folder, name), np.uint8, "r")
        n = struct.unpack("<Q", bytes(self.raw[:8]))[0]
        self.all, self.first = json.loads(bytes(self.raw[8:8 + n])), 8 + n
    def __call__(self, name):
        t = self.all[self.top + name]
        a, b = t["data_offsets"]
        return np.array(self.raw[self.first + a:self.first + b]).view({"F32": "<f4", "F16": "<f2"}[t["dtype"]]).astype(F).reshape(t["shape"])

def linear(T, name, x): return x @ T(name + ".weight").T + T(name + ".bias")
def even(x, eps=1e-6):
    x = x.astype(np.float64)
    m = x.mean(-1, keepdims=True)
    return ((x - m) / np.sqrt(((x - m) ** 2).mean(-1, keepdims=True) + eps)).astype(F)
def norm(T, name, x): return even(x) * T(name + ".weight") + T(name + ".bias")
erf = np.vectorize(math.erf, otypes=[np.float64])
def gelu(x): return (x * (0.5 + 0.5 * erf(x / math.sqrt(2)))).astype(F)
def gelu_tanh(x): return 0.5 * x * (1 + np.tanh(math.sqrt(2 / math.pi) * (x + 0.044715 * x ** 3)))
def silu(x): return x / (1 + np.exp(-x))
def mish(x): return x * np.tanh(np.logaddexp(0, x))
def slide(T, name, x, groups):
    """A convolution of x[rows][channels] that keeps the number of rows."""
    w = T(name + ".weight")
    places = w.shape[2]
    y = np.pad(x, ((places // 2, places // 2), (0, 0)))
    seen = np.lib.stride_tricks.sliding_window_view(y, places, axis=0)  # [rows][channels][places]
    a, b = x.shape[1] // groups, w.shape[0] // groups
    parts = [np.tensordot(seen[:, g * a:(g + 1) * a], w[g * b:(g + 1) * b], axes=([1, 2], [1, 2])) for g in range(groups)]
    return np.concatenate(parts, 1).astype(F) + T(name + ".bias")
def slide_each(T, name, x):
    w = T(name + ".weight")[:, 0]
    seen = np.lib.stride_tricks.sliding_window_view(np.pad(x, ((3, 3), (0, 0))), 7, axis=0)
    return np.einsum("rcp,cp->rc", seen, w).astype(F) + T(name + ".bias")

# ── A sound, and its rows ──────────────────────────────────────────────────
count = 40 * 256 + 100
t = np.arange(count) / 24000
turns = 220 * t + 1.5 * np.sin(2 * np.pi * 5 * t) / 5
sound = 0.1 * sum(np.sin(2 * np.pi * k * turns) / k for k in range(1, 25)) + 0.003 * random.standard_normal(count)
sound = save("in_sound", sound)
window = 0.5 - 0.5 * np.cos(2 * np.pi * np.arange(1024) / 1024)
x = np.pad(sound.astype(np.float64), 512, "reflect")
loud = np.abs(np.fft.rfft(np.stack([x[i * 256:][:1024] * window for i in range(count // 256 + 1)]), axis=1))
def mel(hz): return 2595 * math.log10(1 + hz / 700)
edges = 700 * (10 ** (np.linspace(0, mel(12000), 102) / 2595) - 1)
hz = np.arange(513) * 24000 / 1024
filters = np.stack([np.maximum(0, np.minimum((hz - a) / (b - a), (c - hz) / (c - b))) for a, b, c in zip(edges, edges[1:], edges[2:])])
given = save("rows", np.log(np.maximum(loud @ filters.T, 1e-5)))

# ── The letters ────────────────────────────────────────────────────────────
with open(os.path.join(folder, name + ".txt"), encoding="utf-8", newline="\n") as f:
    known = {line.rstrip("\r\n"): i for i, line in enumerate(f)}
# (the list has no Arabic question mark; the engine takes the Latin one)
said = np.array([known.get(c, known["?"] if c == "\u061f" else 0) for c in words])
if name == "ALL": said = np.array([known["⓪①②③④⑤⑥⑦⑧⑨⑩⑪⑫"[number]], known["〈"], *said, known["〉"]])
save("letters", said)
M = Safe(name + ".safetensors", "ema_model.transformer.")
rows = 96
def read(drop):
    there = np.arange(rows) < len(said)
    ids = np.zeros(rows, int)
    if not drop: ids[:len(said)] = said + 1
    turn = np.arange(rows)[:, None] / 10000 ** (np.arange(0, 512, 2) / 512)
    x = M("text_embed.text_embed.weight")[ids] + np.concatenate([np.cos(turn), np.sin(turn)], 1).astype(F)
    x = x * there[:, None]
    for i in range(4):
        b = f"text_embed.text_blocks.{i}."
        y = gelu(linear(M, b + "pwconv1", norm(M, b + "norm", slide_each(M, b + "dwconv", x))))
        g = np.sqrt((y ** 2).sum(0))
        y = M(b + "grn.gamma")[0, 0] * y * (g / (g.mean() + 1e-6)) + M(b + "grn.beta")[0, 0] + y
        x = (x + linear(M, b + "pwconv2", y)) * there[:, None]
    return x.astype(F)
texts = save("read", read(False)), save("unread", read(True))

# ── The way to go ──────────────────────────────────────────────────────────
noise = save("in_noise", random.standard_normal((rows, 100)))
angle = np.arange(rows)[:, None] / 10000 ** (np.arange(32) / 32)
c, s = np.cos(angle).astype(F), np.sin(angle).astype(F)
def turned(x):
    """x[head][row][64]: neighbours turn together."""
    a, b = x[..., 0::2], x[..., 1::2]
    y = np.empty_like(x)
    y[..., 0::2], y[..., 1::2] = a * c - b * s, a * s + b * c
    return y
def heads(x): return x.reshape(rows, 16, 64).transpose(1, 0, 2)
layers = [{n: (M(f"transformer_blocks.{i}.{n}.weight").T, M(f"transformer_blocks.{i}.{n}.bias")) for n in ("attn_norm.linear", "attn.to_q", "attn.to_k", "attn.to_v", "attn.to_out.0", "ff.ff.0.0", "ff.ff.2")} for i in range(22)]
def way(x, time, free):
    cond = np.zeros((rows, 100), F)
    if not free: cond[:len(given)] = given
    y = linear(M, "input_embed.proj", np.concatenate([x, cond, texts[int(free)]], 1))
    z = mish(slide(M, "input_embed.conv_pos_embed.conv1d.0", y, 16))
    y = y + mish(slide(M, "input_embed.conv_pos_embed.conv1d.2", z, 16))
    a = 1000 * time * np.exp(-math.log(10000) * np.arange(128) / 127)
    e = np.concatenate([np.sin(a), np.cos(a)]).astype(F)
    e = silu(linear(M, "time_embed.time_mlp.2", silu(linear(M, "time_embed.time_mlp.0", e))))
    for l in layers:
        def by(name, x): return x @ l[name][0] + l[name][1]
        g = by("attn_norm.linear", e).reshape(6, 1024)
        v = even(y) * (1 + g[1]) + g[0]
        q, k, w = turned(heads(by("attn.to_q", v))), turned(heads(by("attn.to_k", v))), heads(by("attn.to_v", v))
        score = q @ k.transpose(0, 2, 1) / 8
        score = np.exp(score - score.max(-1, keepdims=True))
        v = (score / score.sum(-1, keepdims=True) @ w).transpose(1, 0, 2).reshape(rows, 1024)
        y = y + g[2] * by("attn.to_out.0", v)
        v = even(y) * (1 + g[4]) + g[3]
        y = (y + g[5] * by("ff.ff.2", gelu_tanh(by("ff.ff.0.0", v)))).astype(F)
    scale, shift = linear(M, "norm_out.linear", e).reshape(2, 1024)
    return linear(M, "proj_out", even(y) * (1 + scale) + shift).astype(F)
times = 1 - np.cos(math.pi / 2 * np.arange(9) / 8)
for i in (0, 5):
    save(f"way_{i}", way(noise, times[i], False))
    save(f"free_{i}", way(noise, times[i], True))
x = noise
for i in range(8):
    a, b = way(x, times[i], False), way(x, times[i], True)
    x = (x + (times[i + 1] - times[i]) * (a + 2 * (a - b))).astype(F)
    print("step", i, flush=True)
save("made", x)

# ── Rows to sound ──────────────────────────────────────────────────────────
V = Torch("vocos.bin")
y = norm(V, "backbone.norm", slide(V, "backbone.embed", given, 1))
for i in range(8):
    b = f"backbone.convnext.{i}."
    z = gelu(linear(V, b + "pwconv1", norm(V, b + "norm", slide_each(V, b + "dwconv", y))))
    y = (y + V(b + "gamma") * linear(V, b + "pwconv2", z)).astype(F)
waves = save("waves", linear(V, "head.out", norm(V, "backbone.final_layer_norm", y)))
m, p = waves[:, :513].astype(np.float64), waves[:, 513:].astype(np.float64)
frames = np.fft.irfft(np.minimum(np.exp(m), 100) * np.exp(1j * p), 1024, axis=1) * window
n = len(given)
y, over = np.zeros((n - 1) * 256 + 1024), np.zeros((n - 1) * 256 + 1024)
for i in range(n):
    y[i * 256:][:1024] += frames[i]
    over[i * 256:][:1024] += window ** 2
save("sound", (y[512:-512] / over[512:-512]))
