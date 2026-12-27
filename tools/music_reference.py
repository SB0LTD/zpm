"""Numbers to compare the music engine with, made with numpy alone from the
model's own files:

    python tools/music_reference.py MODEL_FOLDER OUT_FOLDER

It needs Python 3.10 or later and numpy, about 4 GB of memory and a minute or
two. MODEL_FOLDER is the one the engine reads (tools/sound_engine_music.sig).

The way of the calculation follows ACE-Step 1.5's published code (MIT License,
Copyright (c) 2026 ACEStep: modeling_acestep_v15_turbo.py,
mlx/vae_model.py), Qwen3 as in Hugging Face's transformers (Apache-2.0) and
vector-quantize-pytorch (MIT License, Copyright (c) 2020 Phil Wang:
residual_fsq.py), written anew here in 32-bit numbers. Only what that code
rounds to bf16 before a sine or cosine is rounded here as well.

What goes in is saved too ("in_..."), so that both work on the same."""
import json, os, re, sys, unicodedata
import numpy as np

folder, out = sys.argv[1], sys.argv[2]
os.makedirs(out, exist_ok=True)
random = np.random.default_rng(5)

def save(name, x):
    x = np.ascontiguousarray(x, np.float32)
    x.tofile(os.path.join(out, name + ".f32"))
    print(name, x.shape, "length %.4f" % float(np.sqrt((x.astype(np.float64) ** 2).sum())), flush=True)
    return x

def brain(x):
    """Rounded to bf16, ties to even."""
    b = np.asarray(x, np.float32).view(np.uint32).astype(np.uint64)
    b = (b + 0x7FFF + ((b >> 16) & 1)) >> 16 << 16
    return b.astype(np.uint32).view(np.float32)

# ── Files ──────────────────────────────────────────────────────────────────
class Safetensors:
    def __init__(self, *path):
        self.bytes = np.memmap(os.path.join(folder, *path), np.uint8, "r")
        n = int(self.bytes[:8].view("<u8")[0])
        self.head = json.loads(bytes(self.bytes[8:8 + n]))
        self.start = 8 + n
    def rows(self, name, which=None):
        """All of a tensor, or some of its rows."""
        t = self.head[name]
        a, b = t["data_offsets"]
        raw = self.bytes[self.start + a:self.start + b]
        kind = {"BF16": "<u2", "F32": "<f4", "F16": "<f2"}[t["dtype"]]
        x = np.frombuffer(raw, kind).reshape(t["shape"])
        if which is not None: x = x[which]
        return (x.astype(np.uint32) << 16).view(np.float32) if t["dtype"] == "BF16" else np.array(x, np.float32)
    __call__ = rows

# ── Words ──────────────────────────────────────────────────────────────────
tok = json.load(open(os.path.join(folder, "Qwen3-Embedding-0.6B", "tokenizer.json"), encoding="utf8"))["model"]
vocab = tok["vocab"]
rank = {tuple(m.split(" ")) if isinstance(m, str) else tuple(m): i for i, m in enumerate(tok["merges"])}
seen = [*range(33, 127), *range(161, 173), *range(174, 256)]
letter = {b: chr(b) for b in seen}
for i, b in enumerate(b for b in range(256) if b not in letter): letter[b] = chr(256 + i)
def kind(c):
    if c in "\r\n": return "R"
    if c.isspace(): return "S"
    k = unicodedata.category(c)[0]
    return k if k in "LN" else "O"
# The file's pattern, asked of the letters' kinds instead of the letters.
ends = re.compile(r"'(?:s|t|re|ve|m|ll|d)", re.I)
pieces = [p and re.compile(p) for p in (r"[SO]?L+", r"N", None, r"[SR]*R", r"[SR]+(?![^SR])", r"[SR]+")]
marks = re.compile(r"O+R*")
def cut(text):
    kinds = "".join(map(kind, text))
    at = 0
    while at < len(text):
        m = ends.match(text, at)
        for p in pieces:
            if m: break
            m = p.match(kinds, at) if p else marks.match(kinds, at + (text[at] == " "))
        yield text[at:m.end()]
        at = m.end()
def encode(text):
    ids = []
    for piece in cut(unicodedata.normalize("NFC", text)):
        parts = [letter[b] for b in piece.encode("utf8")]
        while True:
            best = min(((rank.get(p, 1 << 30), i) for i, p in enumerate(zip(parts, parts[1:]))), default=(1 << 30, 0))
            if best[0] == 1 << 30: break
            i = best[1]
            parts[i:i + 2] = [parts[i] + parts[i + 1]]
        ids += [vocab[p] for p in parts]
    return ids
text = "# Caption\nA slow, warm piano ballad with strings; it's sad."
save("tokens", encode(text))
save("tokens_mixed", encode("[Verse 1]\r\n  Na\u00efve cafe\u0301, \u4f60\u597d\u4e16\u754c 2026!!\n\n\n\u05e9\u05dc\u05d5\u05dd  \u0645\u0631\u062d\u0628\u0627\t\u20ac5 \U0001f600 I'LL we've <|im_end|> end   "))

# ── Layers ─────────────────────────────────────────────────────────────────
silu = lambda x: x / (1 + np.exp(-x))
def norm(x, gain): return x / np.sqrt((x * x).mean(-1, keepdims=True) + 1e-6) * gain
def turned(x):
    """x [lines][heads][tokens][128]"""
    f = 1e6 ** -(np.arange(0, 128, 2) / 128)
    a = np.arange(x.shape[2])[:, None] * f
    c, s = np.cos(a).astype(np.float32), np.sin(a).astype(np.float32)
    a, b = x[..., :64], x[..., 64:]
    return np.concatenate((a * c - b * s, b * c + a * s), -1)
def attention(w, p, x, y, places, mask):
    lines, tokens, _ = x.shape
    heads = lambda v, n: v.reshape(lines, v.shape[1], n, 128).transpose(0, 2, 1, 3)
    q = norm(heads(x @ w(p + "q_proj.weight").T, 16), w(p + "q_norm.weight"))
    k = norm(heads(y @ w(p + "k_proj.weight").T, 8), w(p + "k_norm.weight"))
    v = heads(y @ w(p + "v_proj.weight").T, 8)
    if places: q, k = turned(q), turned(k)
    s = q @ np.repeat(k, 2, 1).transpose(0, 1, 3, 2) / np.sqrt(np.float32(128))
    if mask is not None: s = np.where(mask, s, -np.inf)
    s = np.exp(s - s.max(-1, keepdims=True))
    s /= s.sum(-1, keepdims=True)
    z = (s @ np.repeat(v, 2, 1)).transpose(0, 2, 1, 3).reshape(lines, tokens, 2048)
    return z @ w(p + "o_proj.weight").T
def forward(w, p, x):
    return (silu(x @ w(p + "gate_proj.weight").T) * (x @ w(p + "up_proj.weight").T)) @ w(p + "down_proj.weight").T
def near(n):
    i = np.arange(n)
    return np.abs(i[:, None] - i) <= 128
def layers(w, prefix, n, x, causal=False, some_near=False):
    """x [lines][tokens][width]"""
    tokens = x.shape[1]
    for i in range(n):
        p = f"{prefix}layers.{i}."
        mask = np.tril(np.ones((tokens, tokens), bool)) if causal else near(tokens) if some_near and i % 2 == 0 else None
        h = norm(x, w(p + "input_layernorm.weight"))
        x = x + attention(w, p + "self_attn.", h, h, True, mask)
        x = x + forward(w, p + "mlp.", norm(x, w(p + "post_attention_layernorm.weight")))
    return norm(x, w(prefix + "norm.weight"))
def linear(w, p, x): return x @ w(p + ".weight").T + w(p + ".bias")

# ── What a description means ───────────────────────────────────────────────
r = Safetensors("Qwen3-Embedding-0.6B", "model.safetensors")
save("read", layers(r, "", 28, r("embed_tokens.weight", encode(text))[None], causal=True)[0])

# ── Conditions, hints and the painter ──────────────────────────────────────
w = Safetensors("acestep-v15-turbo", "model.safetensors")
said = save("in_said", random.standard_normal((200, 1024)))
save("described", said[:20] @ w("encoder.text_projector.weight").T)
p = "encoder.lyric_encoder."
save("sung", layers(w, p, 8, linear(w, p + "embed_tokens", said)[None], some_near=True)[0])
song = save("in_song", random.standard_normal((750, 64)))
p = "encoder.timbre_encoder."
save("colour", layers(w, p, 4, linear(w, p + "embed_tokens", song)[None], some_near=True)[0, 0])

levels = np.array([8, 8, 8, 5, 5, 5])
basis = np.cumprod([1, *levels[:-1]])
p = "tokenizer.attention_pooler."
x = linear(w, p + "embed_tokens", linear(w, "tokenizer.audio_acoustic_proj", song[:100])).reshape(20, 5, 2048)
x = np.concatenate((np.broadcast_to(w(p + "special_token"), (20, 1, 2048)), x), 1)
x = linear(w, "tokenizer.quantizer.project_in", layers(w, p, 2, x)[:, 0])
save("before_steps", x)
soft = 1 + 1 / (levels - 1)
x = np.clip(np.tanh(x / soft) * soft, -1, 1)
save("sounds", (np.floor((levels - 1) * (x + 1) / 2 + 0.5) * basis).sum(-1))
codes = random.integers(0, 64000, 20)
save("in_sounds", codes)
x = codes[:, None] // basis % levels * (2 / (levels - 1)) - 1
x = linear(w, "detokenizer.embed_tokens", linear(w, "tokenizer.quantizer.project_out", x.astype(np.float32)))
x = layers(w, "detokenizer.", 2, x[:, None] + w("detokenizer.special_tokens"))
save("hints", linear(w, "detokenizer.proj_out", x).reshape(100, 64))

def moment(p, t):
    x = brain(brain(t) * np.float32(1000)) * np.exp(-np.log(np.float32(10000)) * np.arange(128, dtype=np.float32) / 128)
    x = silu(linear(w, p + "linear_1", brain(np.concatenate((np.cos(x), np.sin(x))))))
    x = linear(w, p + "linear_2", x)
    return x, linear(w, p + "time_proj", silu(x)).reshape(6, 2048)
rows = 300
seen_ = save("in_seen", random.standard_normal((40, 2048)))
context = save("in_context", random.standard_normal((rows, 64)))
noise = save("in_noise", random.standard_normal((rows, 64)))
a, b = moment("decoder.time_embed.", 0.9), moment("decoder.time_embed_r.", 0)
last, moves = a[0] + b[0], a[1] + b[1]
x = np.concatenate((context, np.ones_like(context), noise), -1).reshape(rows // 2, 2, 192)
# [out][in][place]
x = (np.einsum("tjc,ocj->to", x, w("decoder.proj_in.1.weight"), optimize=True) + w("decoder.proj_in.1.bias"))[None]
y = linear(w, "decoder.condition_embedder", seen_)[None]
for i in range(24):
    p = f"decoder.layers.{i}."
    m = w(p + "scale_shift_table")[0] + moves
    h = norm(x, w(p + "self_attn_norm.weight")) * (1 + m[1]) + m[0]
    x = x + attention(w, p + "self_attn.", h, h, True, near(rows // 2) if i % 2 == 0 else None) * m[2]
    x = x + attention(w, p + "cross_attn.", norm(x, w(p + "cross_attn_norm.weight")), y, False, None)
    x = x + forward(w, p + "mlp.", norm(x, w(p + "mlp_norm.weight")) * (1 + m[4]) + m[3]) * m[5]
m = w("decoder.scale_shift_table")[0] + last
x = (norm(x, w("decoder.norm_out.weight")) * (1 + m[1]) + m[0])[0]
# [in][out][place]
x = np.einsum("tc,coj->tjo", x, w("decoder.proj_out.1.weight"), optimize=True) + w("decoder.proj_out.1.bias")
save("way", x.reshape(rows, 64))

# ── The planner ────────────────────────────────────────────────────────────
g = Safetensors("acestep-5Hz-lm-0.6B", "model.safetensors")
one = encode(text)
two = one[:5]
follow = 151669 + 1234
for name, ids in (("next_long", one), ("next_short", two)):
    x = layers(g, "model.", 28, g("model.embed_tokens.weight", [*ids, follow])[None], causal=True)[0, -1]
    save(name, g("model.embed_tokens.weight", slice(151669, 151669 + 4096)) @ x)

# ── Sound ──────────────────────────────────────────────────────────────────
v = Safetensors("vae", "diffusion_pytorch_model.safetensors")
def filters(p):
    d = v(p + ".weight_v")
    return d * (v(p + ".weight_g") / np.sqrt((d * d).sum((1, 2), keepdims=True)))
def snake(p, x):
    a, b = np.exp(v(p + ".alpha")).reshape(-1), np.exp(v(p + ".beta")).reshape(-1)
    return x + np.sin(a * x) ** 2 / (b + 1e-9)
def slide(p, x, pad, stride=1, apart=1):
    """x [time][channel]"""
    f = filters(p)
    n, c, k = f.shape
    x = np.pad(x, ((pad, pad), (0, 0)))
    first = np.arange(0, len(x) - (k - 1) * apart, stride)
    y = np.zeros((len(first), n), np.float32)
    for j in range(k): y += x[first + j * apart] @ f[:, :, j].T
    return y + (v(p + ".bias") if p + ".bias" in v.head else 0)
def spread(p, x, stride):
    f = filters(p)
    c, n, k = f.shape
    y = np.zeros(((len(x) - 1) * stride + k, n), np.float32)
    for j in range(k): y[j:j + (len(x) - 1) * stride + 1:stride] += x @ f[:, :, j]
    pad = (stride + 1) // 2
    return y[pad:len(y) - pad] + v(p + ".bias")
def unit(p, x, apart):
    return x + slide(p + ".conv2", snake(p + ".snake2", slide(p + ".conv1", snake(p + ".snake1", x), 3 * apart, 1, apart)), 0)
latent = save("in_latents", random.standard_normal((12, 64)))
x = slide("decoder.conv1", latent, 3)
for i, s in enumerate((10, 6, 4, 4, 2)):
    p = f"decoder.block.{i}."
    x = spread(p + "conv_t1", snake(p + "snake1", x), s)
    for k, apart in enumerate((1, 3, 9)): x = unit(p + f"res_unit{k + 1}", x, apart)
save("sound", slide("decoder.conv2", snake("decoder.snake1", x), 3))
t = np.arange(12 * 1920) / 48000
wave = np.stack((0.4 * np.sin(2 * np.pi * 220 * t), 0.3 * np.sin(2 * np.pi * 331 * t + 1)), -1) + 0.02 * random.standard_normal((len(t), 2))
x = slide("encoder.conv1", save("in_wave", wave), 3)
for i, s in enumerate((2, 4, 4, 6, 10)):
    p = f"encoder.block.{i}."
    for k, apart in enumerate((1, 3, 9)): x = unit(p + f"res_unit{k + 1}", x, apart)
    x = slide(p + "conv1", snake(p + "snake1", x), (s + 1) // 2, s)
save("latents", slide("encoder.conv2", snake("encoder.snake1", x), 1)[:, :64])
