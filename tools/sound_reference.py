"""Numbers to compare the speech engine with, made with numpy alone from the
model's own files:

    python tools/sound_reference.py MODEL_FOLDER OUT_FOLDER

It needs Python 3.10 or later and numpy, about 4 GB of memory and a minute or
two. The way of the calculation follows VoxCPM's published code (Apache-2.0,
github.com/OpenBMB/VoxCPM, voxcpm2.py, minicpm4/model.py, local_dit_v2.py,
unified_cfm.py, audio_vae_v2.py), written anew here in 32-bit numbers. Only
what that code rounds before a sine or cosine is rounded here as well: the
times of the diffusion and the turns of the places.

The .pth file is read with an unpickler that knows the few names a table of
tensors needs and refuses all others: nothing in the file is run."""
import collections, io, json, os, pickle, struct, sys, zipfile
import numpy as np

folder, out = sys.argv[1], sys.argv[2]
os.makedirs(out, exist_ok=True)

def save(name, x):
    x = np.ascontiguousarray(x, np.float32)
    x.tofile(os.path.join(out, name + ".f32"))
    print(name, x.shape, "length %.4f" % float(np.sqrt((x.astype(np.float64) ** 2).sum())), flush=True)

def brain(x):
    """Rounded to bf16, ties to even."""
    b = np.asarray(x, np.float32).view(np.uint32).astype(np.uint64)
    b = (b + 0x7FFF + ((b >> 16) & 1)) >> 16 << 16
    return b.astype(np.uint32).view(np.float32)

# ── Files ──────────────────────────────────────────────────────────────────
class Safetensors:
    def __init__(self, path):
        self.bytes = np.memmap(path, np.uint8, "r")
        n = int(self.bytes[:8].view("<u8")[0])
        self.head = json.loads(bytes(self.bytes[8:8 + n]))
        self.start = 8 + n
    def __call__(self, name):
        t = self.head[name]
        a, b = t["data_offsets"]
        raw = self.bytes[self.start + a:self.start + b]
        if t["dtype"] == "BF16":
            x = (np.frombuffer(raw.tobytes(), "<u2").astype(np.uint32) << 16).view(np.float32)
        elif t["dtype"] == "F32":
            x = np.frombuffer(raw.tobytes(), "<f4")
        else:
            raise ValueError(t["dtype"])
        return x.reshape(t["shape"])

def torch_file(path):
    z = zipfile.ZipFile(path)
    names = z.namelist()
    root = next(n for n in names if n.endswith("data.pkl"))[:-len("data.pkl")]
    kinds = {"FloatStorage": "<f4", "HalfStorage": "<f2", "IntStorage": "<i4", "LongStorage": "<i8", "DoubleStorage": "<f8"}
    def rebuild(storage, offset, size, stride, *_):
        n = int(np.prod(size)) if size else 1
        want, k = [], 1
        for s in reversed(size):
            want.insert(0, k); k *= s
        assert all(s == 1 or a == b for s, a, b in zip(size, stride, want)), "not in one piece"
        return storage[offset:offset + n].reshape(size)
    class Reader(pickle.Unpickler):
        def find_class(self, module, name):
            if (module, name) == ("collections", "OrderedDict"): return collections.OrderedDict
            if (module, name) == ("torch._utils", "_rebuild_tensor_v2"): return rebuild
            if module == "torch" and name in kinds: return name
            raise pickle.UnpicklingError(f"{module}.{name} is not allowed")
        def persistent_load(self, x):
            assert x[0] == "storage"
            return np.frombuffer(z.read(root + "data/" + x[2]), kinds[x[1]])
    everything = Reader(io.BytesIO(z.read(root + "data.pkl"))).load()
    return everything.get("state_dict", everything)

w = Safetensors(os.path.join(folder, "model.safetensors"))
config = json.load(open(os.path.join(folder, "config.json"), encoding="utf8"))
factors = np.array(config["lm_config"]["rope_scaling"]["short_factor"], np.float32)

# ── Words ──────────────────────────────────────────────────────────────────
tok = json.load(open(os.path.join(folder, "tokenizer.json"), encoding="utf8"))["model"]
vocab = tok["vocab"]
rank = {tuple(m.split(" ")) if isinstance(m, str) else tuple(m): i for i, m in enumerate(tok["merges"])}
def encode(text):
    parts = []
    for c in "\u2581" + text.replace(" ", "\u2581"):
        parts += [c] if c in vocab else [f"<0x{b:02X}>" for b in c.encode("utf8")]
    while True:
        best = min(((rank.get(p, 1 << 30), i) for i, p in enumerate(zip(parts, parts[1:]))), default=(1 << 30, 0))
        if best[0] == 1 << 30: break
        i = best[1]
        parts[i:i + 2] = [parts[i] + parts[i + 1]]
    ids = []
    for p in parts:
        clean = p.replace("\u2581", "")
        if len(clean) >= 2 and all("\u4e00" <= c <= "\u9fff" for c in clean) and clean in vocab: ids += [vocab[c] for c in clean]
        else: ids.append(vocab[p])
    return ids
text = "(A warm, slow voice)Hello there, it's 7 o'clock."
save("tokens", encode(text))
save("tokens_mixed", encode("\u4f60\u597d\u4e16\u754c \u4eca\u5929 na\u00efve \u20ac5 \U0001f600 <s> x  y"))

# ── Layers ─────────────────────────────────────────────────────────────────
silu = lambda x: x / (1 + np.exp(-x))
def norm(x, gain): return x / np.sqrt((x * x).mean(-1, keepdims=True) + 1e-5) * gain
def turns(n):
    f = 1 / np.power(np.float32(10000), np.arange(0, 128, 2, dtype=np.float32) / 128)
    a = np.arange(n, dtype=np.float32)[:, None] * (1 / factors) * f
    return brain(np.cos(a)), brain(np.sin(a))
def turned(x, places):
    c, s = turns(places.stop); c, s = c[places], s[places]
    a, b = x[..., :64], x[..., 64:]
    return np.concatenate((a * c - b * s, b * c + a * s), -1)
class Layers:
    def __init__(self, prefix, n, keep=True):
        self.n, self.prefix, self.kept, self.memory = n, prefix, [None] * n, [None] * n
        self.gain, self.keep = w(prefix + "norm.weight"), keep
    def layer(self, i):
        if self.kept[i]: return self.kept[i]
        p = f"{self.prefix}layers.{i}."
        x = {k: w(p + k + ".weight") for k in ("input_layernorm", "post_attention_layernorm", "self_attn.q_proj", "self_attn.k_proj", "self_attn.v_proj", "self_attn.o_proj", "mlp.gate_proj", "mlp.up_proj", "mlp.down_proj")}
        if self.keep: self.kept[i] = x
        return x
    def __call__(self, x, causal, places=True, remember=False):
        """x [lines][tokens][width]"""
        lines, tokens, _ = x.shape
        for i in range(self.n):
            l = self.layer(i)
            h = norm(x, l["input_layernorm"])
            q = (h @ l["self_attn.q_proj"].T).reshape(lines, tokens, 16, 128).transpose(0, 2, 1, 3)
            k = (h @ l["self_attn.k_proj"].T).reshape(lines, tokens, 2, 128).transpose(0, 2, 1, 3)
            v = (h @ l["self_attn.v_proj"].T).reshape(lines, tokens, 2, 128).transpose(0, 2, 1, 3)
            before = self.memory[i][0].shape[2] if remember and self.memory[i] else 0
            if places:
                here = slice(before, before + tokens)
                q, k = turned(q, here), turned(k, here)
            if before: k, v = np.concatenate((self.memory[i][0], k), 2), np.concatenate((self.memory[i][1], v), 2)
            if remember: self.memory[i] = (k, v)
            s = q @ np.repeat(k, 8, 1).transpose(0, 1, 3, 2) / np.sqrt(np.float32(128))
            if causal and tokens > 1: s = np.where(np.tril(np.ones((tokens, tokens), bool)), s, -np.inf)
            s = np.exp(s - s.max(-1, keepdims=True)); s /= s.sum(-1, keepdims=True)
            y = (s @ np.repeat(v, 8, 1)).transpose(0, 2, 1, 3).reshape(lines, tokens, 2048)
            x = x + y @ l["self_attn.o_proj"].T
            h = norm(x, l["post_attention_layernorm"])
            x = x + (silu(h @ l["mlp.gate_proj"].T) * (h @ l["mlp.up_proj"].T)) @ l["mlp.down_proj"].T
        return norm(x, self.gain)
class Line:
    def __init__(self, name): self.w, self.b = w(name + ".weight"), w(name + ".bias")
    def __call__(self, x): return x @ self.w.T + self.b

listener = Layers("feat_encoder.encoder.", 12)
special, hear_in, hear_out = w("feat_encoder.special_token").reshape(1, 1, 1024), Line("feat_encoder.in_proj"), Line("enc_to_lm_proj")
def hear(frames):
    x = np.concatenate((np.repeat(special, len(frames), 0), hear_in(frames)), 1)
    return hear_out(listener(x, False)[:, 0])

rng = np.random.default_rng(5)
frames = (rng.standard_normal((2, 4, 64)) * 0.7).astype(np.float32)
save("frames", frames)
heard = hear(frames)
save("heard", heard)

# ── Reading ────────────────────────────────────────────────────────────────
base, residual = Layers("base_lm.", 28, False), Layers("residual_lm.", 8, False)
round_in, round_out, fusion = Line("fsq_layer.in_proj"), Line("fsq_layer.out_proj"), Line("fusion_concat_proj")
def rounded(h): return round_out(np.round(np.tanh(round_in(h)) * 9) / 9)
ids = encode(text)
words = np.array([103] + [0, 0] + [104] + ids + [101])
sounds = np.zeros(len(words), bool); sounds[1:3] = True
t = w.head["base_lm.embed_tokens.weight"]
table = w.bytes[w.start + t["data_offsets"][0]:w.start + t["data_offsets"][1]].view("<u2").reshape(t["shape"])
x = (table[words].astype(np.uint32) << 16).view(np.float32)
f = np.zeros_like(x); f[sounds] = heard
x[sounds] = heard
h = base(x[None], True, remember=True)[0]
save("base", h[-1])
h[sounds] = rounded(h[sounds])
r = residual(fusion(np.concatenate((h, f), -1))[None], True, places=False, remember=True)[0]
save("residual", r[-1])
led, also = h[-1], r[-1]

# ── A frame ────────────────────────────────────────────────────────────────
E = "feat_decoder.estimator."
painter = Layers(E + "decoder.", 12)
paint_in, paint_before, paint_out = Line(E + "in_proj"), Line(E + "cond_proj"), Line(E + "out_proj")
lead_a, lead_b = Line("lm_to_dit_proj"), Line("res_to_dit_proj")
time_mlp = [Line(E + "time_mlp.linear_1"), Line(E + "time_mlp.linear_2")]
gap_mlp = [Line(E + "delta_time_mlp.linear_1"), Line(E + "delta_time_mlp.linear_2")]
def waves(t):
    e = brain(np.exp(brain(brain(np.arange(512, dtype=np.float32)) * np.float32(-np.log(10000) / 511))))
    a = brain(brain(np.float32(1000) * t) * e)
    return np.concatenate((brain(np.sin(a)), brain(np.cos(a))))
def times(n):
    step = np.float32(-1 / n)
    t = np.array([1 + step * i if i < (n + 1) // 2 else 0 - step * (n - i) for i in range(n + 1)], np.float32)
    t = brain(t)
    c = brain(np.cos(brain(np.float32(np.pi / 2) * t)))
    return brain(t + brain(brain(c - 1) + t))
STEPS, GUIDANCE = 10, 2.0
span = times(STEPS)
def paint(noise, before):
    x = noise.copy()
    t, dt, log = span[0], brain(span[0] - span[1]), []
    top = np.stack((lead_a(led), lead_b(also)))
    for step in range(1, STEPS + 1):
        log.append((float(t), float(dt)))
        if step > max(1, int((STEPS + 1) * 0.04)):
            e = time_mlp[1](silu(time_mlp[0](waves(t)))) + gap_mlp[1](silu(gap_mlp[0](waves(np.float32(0)))))
            tail = np.concatenate((e[None], paint_before(before), paint_in(x)))
            y = paint_out(painter(np.stack((np.concatenate((top, tail)), np.concatenate((top * 0, tail)))), False)[:, -4:])
            yes, no = y
            no = no * ((yes * no).sum() / ((no * no).sum() + 1e-8))
            x = x - dt * (no + GUIDANCE * (yes - no))
        t = brain(t - dt)
        if step < STEPS: dt = brain(t - span[step + 1])
    return x, log
stop_in, stop_out = Line("stop_proj"), w("stop_head.weight")
noise = rng.standard_normal((2, 4, 64)).astype(np.float32)
save("noise", noise)
one, log = paint(noise[0], np.zeros((4, 64), np.float32))
save("times", np.array(log))
save("painted", one)
save("stop", silu(stop_in(led)) @ stop_out.T)

# ── And the next one ───────────────────────────────────────────────────────
curr = hear(one[None])
led = rounded(base(curr[None], True, remember=True)[0, -1])
save("base_next", led)
also = residual(fusion(np.concatenate((led, curr[0])))[None, None], True, places=False, remember=True)[0, -1]
save("residual_next", also)
two, _ = paint(noise[1], one)
save("painted_next", two)
base = residual = painter = listener = None

# ── Latents and sound ──────────────────────────────────────────────────────
v = torch_file(os.path.join(folder, "audiovae.pth"))
def filt(name):
    d = v[name + ".weight_v"].astype(np.float32)
    n = np.sqrt((d.astype(np.float64).reshape(len(d), -1) ** 2).sum(1)).astype(np.float32)
    return d * (v[name + ".weight_g"].reshape(-1) / n).reshape(-1, 1, 1)
def conv(x, name, stride=1, apart=1, single=False):
    """x [channels][time], padded in front only."""
    f, b = filt(name), v[name + ".bias"]
    k = f.shape[2]
    x = np.pad(x, ((0, 0), ((k - 1) * apart + 1 - stride, 0)))
    n = (x.shape[1] - (k - 1) * apart - 1) // stride + 1
    y = np.zeros((f.shape[0], n), np.float32)
    for j in range(k):
        part = x[:, j * apart:j * apart + (n - 1) * stride + 1:stride]
        y += f[:, 0, j, None] * part if single else f[:, :, j] @ part
    return y + b[:, None]
def widen(x, name, stride):
    f, b = filt(name), v[name + ".bias"]
    y = np.zeros((f.shape[1], (x.shape[1] + 1) * stride), np.float32)
    for j in range(f.shape[2]):
        y[:, j:j + (x.shape[1] - 1) * stride + 1:stride] += f[:, :, j].T @ x
    return y[:, :-stride] + b[:, None]
def snake(x, name):
    a = v[name + ".alpha"].reshape(-1, 1)
    return x + np.sin(a * x) ** 2 / (a + 1e-9)
def unit(x, name, apart):
    y = conv(snake(x, name + ".block.0"), name + ".block.1", apart=apart, single=True)
    return x + conv(snake(y, name + ".block.2"), name + ".block.3")

x = conv(frames.reshape(8, 64).T, "decoder.model.0", single=True)
x = conv(x, "decoder.model.1")
for i, stride in zip(range(2, 8), (8, 6, 5, 2, 2, 2)):
    p, q = f"decoder.sr_cond_model.{i}.", f"decoder.model.{i}."
    x = x * v[p + "scale_embed.weight"][3][:, None] + v[p + "bias_embed.weight"][3][:, None]
    x = widen(snake(x, q + "block.0"), q + "block.1", stride)
    for k, apart in ((2, 1), (3, 3), (4, 9)): x = unit(x, f"{q}block.{k}", apart)
save("sound", np.tanh(conv(snake(x, "decoder.model.8"), "decoder.model.9"))[0])

heard = 0.3 * np.sin(np.arange(5120) * 2 * np.pi * 220 / 16000) * (1 + np.sin(np.arange(5120) / 700)) + 0.02 * rng.standard_normal(5120)
save("spoken", heard)
x = conv(heard.astype(np.float32)[None], "encoder.block.0")
for i, stride in zip(range(1, 5), (2, 5, 8, 8)):
    q = f"encoder.block.{i}."
    for k, apart in ((0, 1), (1, 3), (2, 9)): x = unit(x, f"{q}block.{k}", apart)
    x = conv(snake(x, q + "block.3"), q + "block.4", stride=stride)
save("latents", conv(x, "encoder.fc_mu").T)
