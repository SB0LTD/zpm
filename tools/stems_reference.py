"""Numbers to compare the engine that takes recordings apart with, made with
numpy alone from the model's own file:

    python tools/stems_reference.py MODEL_FOLDER OUT_FOLDER

It needs Python 3.10 or later and numpy, about 4 GB of memory and a few
minutes. MODEL_FOLDER holds MelBandRoformer.ckpt of KimberleyJSN/melbandroformer
or model.safetensors of HiDolen/Mini-BS-RoFormer-18M.

The way of the calculation follows "Mel-Band RoFormer" (arXiv 2310.01809) and
"Band-Split RoPE Transformer" (arXiv 2309.02612), lucidrains/BS-RoFormer (MIT
License, Copyright (c) 2023 Phil Wang) for the first model and the second
one's own description (MIT License, HiDolen); the bands of the first are laid
as librosa lays its mel filters (ISC License). Written anew here, in 32-bit
numbers. Pieces of one second instead of eight keep it short.

The .ckpt file is read with an unpickler that knows the few names a table of
tensors needs and refuses all others: nothing in the file is run. What goes in
is saved too ("in_..."), so that both work on the same."""
import collections, io, json, os, pickle, sys, zipfile
import numpy as np

folder, out = sys.argv[1], sys.argv[2]
os.makedirs(out, exist_ok=True)
F = np.float32
rate, size, bins = 44100, 2048, 1025
piece = rate

def save(name, x):
    x = np.ascontiguousarray(x, F)
    assert np.isfinite(x).all(), name
    x.tofile(os.path.join(out, name + ".f32"))
    print(name, x.shape, "length %.4f" % float(np.sqrt((x.astype(np.float64) ** 2).sum())), flush=True)
    return x

# ── The files ──────────────────────────────────────────────────────────────
def torch_file(path):
    z = zipfile.ZipFile(path)
    root = next(n for n in z.namelist() if n.endswith("data.pkl"))[:-len("data.pkl")]
    def rebuild(storage, first, shape, steps, *rest):
        n = int(np.prod(shape, dtype=np.int64))
        want, k = [], 1
        for s in reversed(shape): want.insert(0, k); k *= s
        assert all(a == b or s == 1 for a, b, s in zip(steps, want, shape))
        return storage[first:first + n].reshape(shape)
    class Reader(pickle.Unpickler):
        def find_class(self, module, name):
            if (module, name) == ("collections", "OrderedDict"): return collections.OrderedDict
            if (module, name) == ("torch._utils", "_rebuild_tensor_v2"): return rebuild
            if (module, name) == ("torch", "FloatStorage"): return "<f4"
            raise pickle.UnpicklingError(f"{module}.{name} is not allowed")
        def persistent_load(self, x):
            assert x[0] == "storage"
            return np.frombuffer(z.read(root + "data/" + x[2]), x[1])
    return dict(Reader(io.BytesIO(z.read(root + "data.pkl"))).load())
def safe_file(path):
    raw = np.memmap(path, np.uint8, "r")
    n = int(raw[:8].view("<u8")[0])
    head = json.loads(bytes(raw[8:8 + n]))
    head.pop("__metadata__", None)
    assert all(t["dtype"] == "F32" for t in head.values())
    return {k: np.frombuffer(raw[8 + n + t["data_offsets"][0]:8 + n + t["data_offsets"][1]], "<f4").reshape(t["shape"]) for k, t in head.items()}

older = os.path.exists(os.path.join(folder, "MelBandRoformer.ckpt"))
T = torch_file(os.path.join(folder, "MelBandRoformer.ckpt")) if older else safe_file(os.path.join(folder, "model.safetensors"))
hop = 441 if older else 512
parts = ["vocals"] if older else ["bass", "drums", "other", "vocals"]

# ── Bands: lists of waves ──────────────────────────────────────────────────
if older:
    top = 15 + np.log(22050 / 1000) * 27 / np.log(6.4)
    mel = np.linspace(0, top, 62)
    edge = np.where(mel < 15, mel * 200 / 3, 1000 * np.exp((mel - 15) * np.log(6.4) / 27))
    hz = np.arange(bins) * rate / size
    inside = [(hz > edge[i]) & (hz < edge[i + 2]) for i in range(60)]
    inside[0][0] = inside[59][-1] = True
    bands = [np.flatnonzero(x) for x in inside]
else:
    ends = np.cumsum([0] + [2] * 24 + [4] * 12 + [12] * 8 + [24] * 8 + [48] * 8 + [128, 129])
    assert ends[-1] == bins
    bands = [np.arange(a, b) for a, b in zip(ends, ends[1:])]
over = np.zeros(bins)
for b in bands: over[b] += 1
assert over.min() >= 1

# ── Waves, [moment][wave][ear] ─────────────────────────────────────────────
hann = 0.5 - 0.5 * np.cos(2 * np.pi * np.arange(size) / size)
def forward(x):
    y = np.pad(x.astype(np.float64), ((0, 0), (size // 2, size // 2)), "reflect")
    n = 1 + x.shape[1] // hop
    at = np.arange(n)[:, None] * hop + np.arange(size)
    return np.fft.rfft(y[:, at] * hann, axis=-1).transpose(1, 2, 0)
def backward(z, n):
    y = np.fft.irfft(z.transpose(2, 0, 1), size, axis=-1) * hann
    whole = np.zeros((2, (y.shape[1] - 1) * hop + size))
    even = np.zeros(whole.shape[1])
    for t in range(y.shape[1]):
        whole[:, t * hop:t * hop + size] += y[:, t]
        even[t * hop:t * hop + size] += hann ** 2
    a = size // 2
    return whole[:, a:a + n] / even[a:a + n]
def pairs(z):
    """[moment][wave][left, right][real, imaginary]"""
    return np.stack([z.real, z.imag], -1).astype(F)

# ── The network, rows [line][token][channel] ───────────────────────────────
from math import erf
def gelu(x):
    # The error function from a fine table, straight between its places:
    # off by less than 1e-7.
    step = 1 / 2048
    grid = np.arange(-6, 6 + step, step)
    global table
    if "table" not in globals(): table = np.array([0.5 * (1 + erf(v / 2 ** 0.5)) for v in grid])
    return (x * np.interp(x, grid, table)).astype(F)
def sigmoid(x): return 1 / (1 + np.exp(-x))
def linear(x, name):
    y = x @ T[name + ".weight"].T
    return y + T[name + ".bias"] if name + ".bias" in T else y
def norm(x, name):
    if older:
        n = np.maximum(np.sqrt((x * x).sum(-1, keepdims=True)), F(1e-12))
        return x / n * F(x.shape[-1] ** 0.5) * T[name + ".gamma"]
    return x / np.sqrt((x * x).mean(-1, keepdims=True) + F(1e-6)) * T[name + ".weight"]
def turned(x, speeds, n):
    """x[line][head][token][lane]; tokens from n on do not turn."""
    a = np.arange(x.shape[2])[:, None] * speeds.astype(np.float64)
    a[n:] = 0
    c, s = np.cos(a).astype(F), np.sin(a).astype(F)
    y = np.empty_like(x)
    if older:
        u, v = x[..., 0::2], x[..., 1::2]
        y[..., 0::2], y[..., 1::2] = u * c - v * s, v * c + u * s
    else:
        k = x.shape[-1] // 2
        u, v = x[..., :k], x[..., k:]
        y[..., :k], y[..., k:] = u * c - v * s, v * c + u * s
    return y
def attend(q, k, v):
    a = q @ k.transpose(0, 1, 3, 2) / F(q.shape[-1] ** 0.5)
    a = np.exp(a - a.max(-1, keepdims=True))
    y = (a / a.sum(-1, keepdims=True)) @ v
    return y.transpose(0, 2, 1, 3)
def heads(x, n): return x.reshape(*x.shape[:2], n, -1).transpose(0, 2, 1, 3)
def layer(x, i, way, n):
    if older:
        p = f"layers.{i}.{way}.layers.0."
        y = norm(x, p + "0.norm")
        q, k, v = (heads(t, 8) for t in np.split(linear(y, p + "0.to_qkv"), 3, -1))
        speeds = T[p + "0.rotary_embed.freqs"]
        y_ = attend(turned(q, speeds, n), turned(k, speeds, n), v) * sigmoid(linear(y, p + "0.to_gates"))[..., None]
        x = x + linear(y_.reshape(*x.shape[:2], -1), p + "0.to_out.0")
        x = x + linear(gelu(linear(norm(x, p + "1.net.0"), p + "1.net.1")), p + "1.net.4")
        return norm(x, f"layers.{i}.{way}.norm")
    p = f"model.layers.{i}.{way}.layers.0."
    y = norm(x, p + "input_layernorm")
    q = heads(linear(y, p + "self_attn.q_proj"), 8)
    k, v = (np.repeat(heads(linear(y, p + f"self_attn.{c}_proj"), 4), 2, 1) for c in "kv")
    speeds = T["model.rotary_emb.inv_freq"]
    x = x + linear(attend(turned(q, speeds, n), turned(k, speeds, n), v).reshape(*x.shape[:2], -1), p + "self_attn.o_proj")
    y = norm(x, p + "post_attention_layernorm")
    return x + linear(gelu(linear(y, p + "mlp.gate_proj")) * linear(y, p + "mlp.up_proj"), p + "mlp.down_proj")
def think(z, tell=None):
    """The factors: for each part [moment][wave][ear], and as the engine
    keeps them, band after band."""
    x = pairs(z)
    n = len(x)
    head = "band_split.to_features." if older else "model.band_split.to_features."
    rows = np.stack([linear(norm(x[:, b].reshape(n, -1), f"{head}{i}.0"), f"{head}{i}.1") for i, b in enumerate(bands)])
    if not older:
        rows = np.pad(rows, ((0, 4), (0, 4), (0, 0)))
        rows[-4:, -4:] = T["model.register_tokens"].transpose(1, 0, 2)
    if tell: tell("rows_0", rows)
    for i in range(6 if older else 8):
        rows = layer(rows, i, 0, n)
        rows = layer(rows.transpose(1, 0, 2), i, 1, len(bands)).transpose(1, 0, 2)
        if tell and i == 0: tell("rows_1", rows)
    if tell: tell("rows_all", rows)
    factors = np.zeros((len(parts), n, bins, 2), np.complex128)
    kept = []
    for i, b in enumerate(bands):
        y = rows[i, :n]
        if older:
            p = f"mask_estimators.0.to_freqs.{i}.0."
            y = linear(np.tanh(linear(np.tanh(linear(y, p + "0")), p + "2")), p + "4")
            u, v = np.split(y, 2, -1)
            y = (u * sigmoid(v))[:, None]
        else:
            y = norm(y, "model.final_norm")
            y = np.stack([linear(y, f"mask_estimators.{j}.to_freq_mlps.{i}") for j in range(4)], 1)
        kept.append(y.reshape(-1))
        y = y.reshape(n, len(parts), len(b), 2, 2).transpose(1, 0, 2, 3, 4)
        factors[:, :, b] += y[..., 0] + 1j * y[..., 1]
    if tell: tell("factors", np.concatenate(kept))
    return factors / over[:, None]
def separate(x, tell=None):
    z = forward(x)
    if tell: tell("waves", pairs(z))
    return np.stack([backward(z * f, x.shape[1]) for f in think(z, tell)])

# ── A sound: a sung tone, a bass, chords, beats of noise ───────────────────
def song(seconds):
    n = int(seconds * rate)
    random = np.random.default_rng(5)
    t = np.arange(n) / rate
    def harmonics(hz, k, fall): return sum(np.sin(2 * np.pi * j * hz * t + j) / j ** fall for j in range(1, k + 1))
    wave = 220 * t - 6 / (2 * np.pi * 5.5) * np.cos(2 * np.pi * 5.5 * t)
    voice = sum(np.sin(2 * np.pi * j * wave) * (np.exp(-((j * 220 - 700) / 250) ** 2) + 0.6 * np.exp(-((j * 220 - 1200) / 300) ** 2) + 0.05) for j in range(1, 30))
    voice *= np.clip(np.sin(2 * np.pi * 0.8 * t) + 0.6, 0, 1)
    bass = harmonics(55, 6, 1.5)
    chord = harmonics(261.6, 8, 1.2) + harmonics(329.6, 8, 1.2) + harmonics(392, 8, 1.2)
    beat = np.exp(-(t % 0.5) * 30)
    drums = beat * (random.standard_normal(n) + 2 * np.sin(2 * np.pi * 60 * (t % 0.5)))
    left = 0.25 * voice + 0.2 * bass + 0.08 * chord + 0.2 * drums
    right = 0.25 * voice + 0.2 * bass + 0.05 * np.roll(chord, 300) + 0.17 * drums
    y = np.stack([left, right])
    return (y / np.abs(y).max() * 0.8).astype(F)

one = save("in_piece", song(1))
done = separate(one, save)
for name, x in zip(parts, done): save("piece_" + name, x)

# A longer one, in pieces that lie half over each other.
whole = save("in_sound", song(1.5))
step, fade = piece // 2, piece // 10
share = np.ones(piece)
share[:fade] = np.linspace(0, 1, fade)
share[-fade:] = np.linspace(1, 0, fade)
n = whole.shape[1]
before = piece - step
wide = np.zeros((len(parts), 2, n + 3 * piece))
weight = np.zeros(n + 3 * piece)
def folded(i):
    k = i % (2 * (n - 1))
    return np.where(k >= n, 2 * (n - 1) - k, k)
start = -before
while start < n:
    x = whole[:, folded(np.arange(start, start + piece))]
    at = start + before
    wide[:, :, at:at + piece] += separate(x) * share
    weight[at:at + piece] += share
    start += step
for name, x in zip(parts, wide): save("whole_" + name, x[:, before:before + n] / weight[before:before + n])
