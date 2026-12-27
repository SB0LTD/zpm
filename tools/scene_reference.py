"""Numbers to compare the engine for scenes and sounds with, made with numpy
alone from the model's own files:

    python tools/scene_reference.py MODEL_FOLDER OUT_FOLDER

It needs Python 3.10 or later and numpy, about 1 GB of memory and a minute or
two. MODEL_FOLDER holds dit_Q8_0.gguf, t5_encoder.gguf and vocoder.gguf of
audiohacking/dasheng-audiogen-GGUF, and google/flan-t5-large's spiece.model.

The way of the calculation follows Dasheng-AudioGen's own program (Apache-2.0,
Xiaomi's mispeech: dit.py, attention.py, modules.py, content_adapter.py,
scheduler.py, vocos.py, modeling_dasheng_audiogen.py) and transformers'
modeling_t5.py (Apache-2.0). Written anew here, in 32-bit numbers. The matrices
are read as the file has them, in 8 bits, so both work on the same.

What goes in is saved too ("in_...")."""
import math, os, struct, sys
import numpy as np

folder, out = sys.argv[1:3]
os.makedirs(out, exist_ok=True)
F = np.float32
random = np.random.default_rng(5)

def save(name, x):
    x = np.ascontiguousarray(x, F)
    assert np.isfinite(x).all(), name
    x.tofile(os.path.join(out, name + ".f32"))
    print(name, x.shape, "length %.4f" % float(np.sqrt((x.astype(np.float64) ** 2).sum())), flush=True)
    return x

# ── The files ──────────────────────────────────────────────────────────────
class Tensors:
    """GGUF, version 3: https://github.com/ggml-org/ggml/blob/master/docs/gguf.md"""
    def __init__(self, name):
        self.raw = np.memmap(os.path.join(folder, name), np.uint8, "r")
        self.at = 0
        assert bytes(self.take(4)) == b"GGUF" and self.number("I") == 3
        tensors, facts = self.number("Q"), self.number("Q")
        for _ in range(facts):
            self.word(); self.value(self.number("I"))
        self.all = {}
        for _ in range(tensors):
            name = self.word()
            shape = [self.number("Q") for _ in range(self.number("I"))][::-1]
            self.all[name] = shape, self.number("I"), self.number("Q")
        self.first = (self.at + 31) // 32 * 32
    def take(self, n):
        self.at += n
        return self.raw[self.at - n:self.at]
    def number(self, kind): return struct.unpack("<" + kind, bytes(self.take(struct.calcsize(kind))))[0]
    def word(self): return bytes(self.take(self.number("Q"))).decode()
    def value(self, kind):
        if kind == 8: return self.word()
        if kind == 9:
            inner, n = self.number("I"), self.number("Q")
            return [self.value(inner) for _ in range(n)]
        return self.number({0: "B", 1: "b", 2: "H", 3: "h", 4: "I", 5: "i", 6: "f", 7: "?", 10: "Q", 11: "q", 12: "d"}[kind])
    def __call__(self, name, shape=None):
        have, kind, at = self.all[name]
        n = int(np.prod(have))
        size = {0: 4 * n, 1: 2 * n, 8: n // 32 * 34}[kind]
        raw = np.array(self.raw[self.first + at:self.first + at + size])
        if kind == 0: x = raw.view("<f4")
        elif kind == 1: x = raw.view("<f2").astype(F)
        else:
            raw = raw.reshape(-1, 34)
            x = raw[:, 2:].view(np.int8).astype(F) * raw[:, :2].copy().view("<f2").astype(F)
        return x.reshape(shape or have)
def linear(T, name, x, bias=True):
    y = x @ T(name + ".weight").T
    return y + T(name + ".bias") if bias else y
def even(x, eps):
    x = x.astype(np.float64)
    m = x.mean(-1, keepdims=True)
    return ((x - m) / np.sqrt(((x - m) ** 2).mean(-1, keepdims=True) + eps)).astype(F)
def norm(T, name, x, eps): return even(x, eps) * T(name + ".weight") + T(name + ".bias")
erf = np.frompyfunc(math.erf, 1, 1)
def gelu(x): return x * (0.5 + 0.5 * erf(x / math.sqrt(2)).astype(F))
def soft(x):
    x = np.exp(x - x.max(-1, keepdims=True))
    return x / x.sum(-1, keepdims=True)
def silu(x): return x / (1 + np.exp(-x))
def cut(x, heads): return x.reshape(len(x), heads, -1).transpose(1, 0, 2)
def look(q, k, v):
    y = soft(q @ k.transpose(0, 2, 1) / F(math.sqrt(q.shape[-1]))) @ v
    return y.transpose(1, 0, 2).reshape(y.shape[1], -1)

# ── The words ──────────────────────────────────────────────────────────────
def message(b):
    """A protobuf's fields: sentencepiece_model.proto."""
    p, o = 0, []
    def whole():
        nonlocal p
        shift = v = 0
        while True:
            c = b[p]; p += 1; v |= (c & 127) << shift; shift += 7
            if c < 128: return v
    while p < len(b):
        tag = whole(); kind = tag & 7
        if kind == 0: v = whole()
        else:
            n = {1: 8, 5: 4}.get(kind) or whole()
            v = b[p:p + n]; p += n
        o.append((tag >> 3, v))
    return o
with open(os.path.join(folder, "spiece.model"), "rb") as f: list_ = [dict(message(v)) for k, v in message(f.read()) if k == 1]
score = lambda p: struct.unpack("<f", p[2])[0] if 2 in p else 0.0
known = {p[1].decode(): (i, score(p)) for i, p in enumerate(list_) if p.get(3, 1) == 1}
worst = min(s for _, s in known.values()) - 10
def pieces(text):
    """The likeliest cut (paper 1808.06226); for plain English letters."""
    t = "".join("\u2581" + w for w in text.split())
    best = [(0.0, 0, 0)] + [(-1e30, 0, 0)] * len(t)
    for i in range(len(t)):
        for j in range(i + 1, min(len(t), i + 40) + 1):
            piece = known.get(t[i:j]) or ((2, worst) if j == i + 1 else None)
            if piece and best[i][0] + piece[1] > best[j][0]: best[j] = best[i][0] + piece[1], i, piece[0]
    ids, i = [], len(t)
    while i:
        _, start, piece = best[i]
        if not (piece == 2 and ids and ids[-1] == 2): ids.append(piece)
        i = start
    return ids[::-1] + [1]
text = "<|caption|> A dog barks twice in a quiet yard. <|asr|> Come here, Bruno! <|sfx|> loud barking"
with open(os.path.join(out, "in_text.txt"), "w", encoding="utf-8", newline="") as f: f.write(text)
ids = pieces(text)
save("ids", np.array(ids))

R = Tensors("t5_encoder.gguf")
def bucket(d):
    n, side = abs(d), 16 if d > 0 else 0
    return side + (n if n < 8 else min(15, 8 + int(math.log(n / 8) / math.log(16) * 8)))
def rms(x, gain): return x / np.sqrt((x.astype(np.float64) ** 2).mean(-1, keepdims=True) + 1e-6).astype(F) * gain
n = len(ids)
x = R("token_embd.weight")[ids]
table = R("enc.blk.0.attn_rel_b.weight")
near = table[[[bucket(k - q) for k in range(n)] for q in range(n)]].transpose(2, 0, 1)
for i in range(24):
    own = f"enc.blk.{i}."
    y = rms(x, R(own + "attn_norm.weight"))
    q, k, v = (cut(linear(R, own + "attn_" + c, y, False), 16) for c in "qkv")
    y = soft(q @ k.transpose(0, 2, 1) + near) @ v
    x = x + linear(R, own + "attn_o", y.transpose(1, 0, 2).reshape(n, -1), False)
    y = rms(x, R(own + "ffn_norm.weight"))
    a = linear(R, own + "ffn_gate", y, False)
    a = 0.5 * a * (1 + np.tanh(math.sqrt(2 / math.pi) * (a + 0.044715 * a ** 3)))
    x = x + linear(R, own + "ffn_down", (a * linear(R, own + "ffn_up", y, False)).astype(F), False)
hidden = save("read", rms(x, R("enc.output_norm.weight")))

# ── The description ────────────────────────────────────────────────────────
D = Tensors("dit_Q8_0.gguf")
x = linear(D, "content_encoder.text_encoder.proj", hidden)
asked = D("instruction_embedding", (14, 1024))
w, b = D("content_adapter.attn.in_proj_weight"), D("content_adapter.attn.in_proj_bias")
q, k, v = (cut(z @ w[i * 1024:(i + 1) * 1024].T + b[i * 1024:(i + 1) * 1024], 16) for i, z in enumerate((x, asked, asked)))
x = norm(D, "content_adapter.norm", x + linear(D, "content_adapter.attn.out_proj", look(q, k, v)), 1e-5)
mean = x.mean(0, keepdims=True)
long = linear(D, "content_adapter.global_duration_mlp.3", np.maximum(0, linear(D, "content_adapter.global_duration_mlp.0", mean)))
save("seconds", np.exp(long[0]) - 1)
described = save("described", x @ D("content_adapter.content_proj.weight", (1024, 1024)).T + D("content_adapter.content_proj.bias"))

# ── The steps ──────────────────────────────────────────────────────────────
steps, rows, guidance = 25, 24, 5.0
t = np.linspace(0, 1, steps + 1, dtype=F)
level = 1 - (t - (np.cos(F(math.pi / 2) * t) - 1 + t))
save("levels", level)
angle = np.arange(rows)[:, None] * 10000.0 ** (-np.arange(32) / 32)
c, s = (np.concatenate([f(angle)] * 2, 1).astype(F) for f in (np.cos, np.sin))
def turn(x): return x * c + np.concatenate([-x[..., 32:], x[..., :32]], -1) * s
def lead(T, own, q, k, v, turned):
    q, k = norm(T, own + "norm_q", cut(q, 24), 1e-5), norm(T, own + "norm_k", cut(k, 24), 1e-5)
    if turned: q, k = turn(q), turn(k)
    return linear(T, own + "proj", look(q, k, cut(v, 24)))
def attend(own, x, y, turned): return lead(D, own, linear(D, own + "to_q", x, False), linear(D, own + "to_k", y, False), linear(D, own + "to_v", y, False), turned)
def ask(x, step, words, along):
    """x[rows][1280] at a step; all rows of `along` are the same."""
    time = np.float32(np.trunc(level[step] * F(1000)))
    a = time * np.exp(-math.log(10000) * np.arange(128) / 128)
    a = np.concatenate([np.cos(a), np.sin(a)]).astype(F)[None]
    time = silu(linear(D, "backbone.time_embed.mlp.2", silu(linear(D, "backbone.time_embed.mlp.0", a))))
    words = linear(D, "backbone.context_embed.2", silu(linear(D, "backbone.context_embed.0", words)))
    x = x @ D("backbone.patch_embed.proj.weight", (1536, 1280)).T + D("backbone.patch_embed.proj.bias")
    kept = []
    for i in range(33):
        own = f"backbone.in_blocks.{i}." if i < 16 else "backbone.mid_block." if i == 16 else f"backbone.out_blocks.{i - 17}."
        if i > 16: x = linear(D, own + "skip_linear", norm(D, own + "skip_norm", np.concatenate([x, kept.pop()], 1), 1e-5))
        r = linear(D, own + "adaln.time_ada", time).reshape(6, 1536)
        y = norm(D, own + "norm1", x, 1e-5) * (1 + r[1]) + r[0]
        x = x + np.tanh(1 - r[2]) * attend(own + "attn.", y, y, True)
        x = x + linear(D, own + "ta_context_projection", norm(D, own + "ta_context_norm", along[None], 1e-5), False)
        x = x + attend(own + "cross_attn.", norm(D, own + "norm2", x, 1e-5), norm(D, own + "norm_context", words, 1e-5), False)
        y = linear(D, own + "mlp.net.0.proj", norm(D, own + "norm3", x, 1e-5) * (1 + r[4]) + r[3])
        x = x + (1 - r[5]) * linear(D, own + "mlp.net.2", (y[:, :6144] * gelu(y[:, 6144:])).astype(F))
        if i < 16: kept.append(x)
    r = linear(D, "backbone.time_ada_final", time).reshape(2, 1536)
    x = linear(D, "backbone.final_block.linear", norm(D, "backbone.final_block.norm", x, 1e-5) * (1 + r[1]) + r[0])
    return slide(D, "backbone.final_block.final_layer", x)
def slide(T, name, x):
    w = T(name + ".weight")
    edge = w.shape[2] // 2
    y = np.pad(x, ((edge, edge), (0, 0)))
    return sum(y[j:j + len(x)] @ w[:, :, j].T for j in range(w.shape[2])) + T(name + ".bias")
x = save("in_noise", random.standard_normal((rows, 1280)))
def both(x, step): return ask(x, step, np.zeros_like(described), np.zeros(1024, F)), ask(x, step, described, D("dummy_ta_embed"))
a, b = both(x, 0)
save("way_0", np.concatenate([a, b]))
save("next_0", x + (level[1] - level[0]) * (a + F(guidance) * (b - a)))
save("way_17", np.concatenate(both(x, 17)))

# ── The sound ──────────────────────────────────────────────────────────────
V = Tensors("vocoder.gguf")
x = save("in_latents", random.standard_normal((12, 1280)))
w = V("upsampler.weight")
x = np.stack([x @ w[:, :, u] for u in range(2)], 1).reshape(24, 1280) + V("upsampler.bias")
top = "decoder.backbone."
x = norm(V, top + "norm", slide(V, top + "embed", x), 1e-6)
for i in range(12):
    own = f"{top}convnext.{i}."
    w = V(own + "dwconv.weight", (1280, 7))
    y = np.pad(x, ((3, 3), (0, 0)))
    y = sum(y[j:j + len(x)] * w[:, j] for j in range(7)) + V(own + "dwconv.bias")
    y = gelu(linear(V, own + "pwconv1", norm(V, own + "norm", y, 1e-6))).astype(F)
    x = x + V(own + "gamma") * linear(V, own + "pwconv2", y)
x = save("waves", linear(V, "decoder.head.out", norm(V, top + "final_layer_norm", x, 1e-6))).astype(np.float64)
loud, begin = np.minimum(np.exp(x[:, :641]), 100), x[:, 641:]
frames = np.fft.irfft(loud * np.exp(1j * begin), 1280, axis=1)
window = 0.5 - 0.5 * np.cos(2 * np.pi * np.arange(1280) / 1280)
total, over = np.zeros((2, 23 * 320 + 1280))
for r in range(24):
    total[r * 320:][:1280] += frames[r] * window
    over[r * 320:][:1280] += window ** 2
save("sound", (total[480:-480] / over[480:-480]))
