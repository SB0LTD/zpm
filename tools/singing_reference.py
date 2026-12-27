"""Numbers to compare the engine for songs in another voice with, made with
numpy alone from the model's own files:

    python -I tools/singing_reference.py MODEL_FOLDER OUT_FOLDER

It needs Python 3.10 or later and numpy, about 1 GB of memory and a minute.
MODEL_FOLDER holds model-svc.pt (or model-svc-mf.pt) of
Soul-AILab/SoulX-Singer, rmvpe.pt, and model.safetensors of
openai/whisper-base as whisper-base.safetensors.

The way of the calculation follows SoulX-Singer's own program (Apache-2.0,
Soul-AILab: soulxsinger_svc.py, flow_matching.py, llama.py, vocoder.py,
mel_transform.py, whisper_encoder.py, f0_extraction.py), RMVPE (Apache-2.0,
github.com/Dream-High/RMVPE) and transformers' Whisper (Apache-2.0). Written
anew here, in 32-bit numbers. That of model-svc-mf.pt follows an open request
to that program by somebody else; its makers have not said how it is used.

Nothing in the files is run: the table of names is read with a reader that
knows only what a list of tensors needs. What goes in is saved too
("in_...")."""
import json, math, os, pickle, struct, sys, zipfile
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
    def __contains__(self, name): return name in self.all
    def __call__(self, name):
        (kind, key), first, shape, steps = self.all[name]
        n, want = 1, []
        for k in shape[::-1]: want.insert(0, n); n *= k
        assert all(a == b or k == 1 for a, b, k in zip(steps, want, shape)), name
        size = np.dtype(kind).itemsize
        at = self.at["data/" + key] + first * size
        return np.array(self.raw[at:at + n * size]).view(kind).astype(F).reshape(shape)
class Safe:
    def __init__(self, name):
        self.raw = np.memmap(os.path.join(folder, name), np.uint8, "r")
        n = struct.unpack("<Q", bytes(self.raw[:8]))[0]
        self.all, self.first = json.loads(bytes(self.raw[8:8 + n])), 8 + n
    def __call__(self, name):
        t = self.all[name]
        a, b = t["data_offsets"]
        return np.array(self.raw[self.first + a:self.first + b]).view({"F32": "<f4", "F16": "<f2"}[t["dtype"]]).astype(F).reshape(t["shape"])

def linear(T, name, x, bias=True):
    y = x @ T(name + ".weight").T
    return y + T(name + ".bias") if bias else y
def norm(T, name, x, eps):
    x = x.astype(np.float64)
    m = x.mean(-1, keepdims=True)
    return ((x - m) / np.sqrt(((x - m) ** 2).mean(-1, keepdims=True) + eps)).astype(F) * T(name + ".weight") + T(name + ".bias")
erf = np.vectorize(math.erf, otypes=[np.float64])
def gelu(x): return (x * (0.5 + 0.5 * erf(x / math.sqrt(2)))).astype(F)
def silu(x): return x / (1 + np.exp(-x))
def soft(x):
    x = np.exp(x - x.max(-1, keepdims=True))
    return x / x.sum(-1, keepdims=True)
def heads(x): return x.reshape(len(x), -1, 64).transpose(1, 0, 2)
def look(q, k, v): return (soft(q @ k.transpose(0, 2, 1) / F(8)) @ v).transpose(1, 0, 2).reshape(q.shape[1], -1)

# ── Sounds to read ─────────────────────────────────────────────────────────
rows = 48
def sound(rate):
    """A buzz that glides around 220 Hz, with some noise: 0.96 seconds."""
    n = rows * rate // 50
    t = np.arange(n) / rate
    turns = 220 * t + 1.5 * np.sin(2 * np.pi * 5 * t) / 5
    x = sum(np.sin(2 * np.pi * k * turns) / k for k in range(1, 25))
    return (0.2 * x + 0.003 * random.standard_normal(n)).astype(F)
low, high = save("in_low", sound(16000)), save("in_high", sound(24000))
def waves(x, size, hop, lead, n):
    x = np.pad(x.astype(np.float64), size, "reflect")
    w = 0.5 - 0.5 * np.cos(2 * np.pi * np.arange(size) / size)
    return np.abs(np.fft.rfft(np.stack([x[size + i * hop - lead:][:size] * w for i in range(n)]), axis=1))
def filters(rate, size, bands, edges):
    hz = np.arange(size // 2 + 1) * rate / size
    f = [np.maximum(0, np.minimum((hz - a) / (b - a), (c - hz) / (c - b))) * 2 / (c - a) for a, b, c in zip(edges, edges[1:], edges[2:])]
    assert len(f) == bands
    return np.stack(f)
def mel(hz): return 2595 * math.log10(1 + hz / 700)
edges = 700 * (10 ** (np.linspace(mel(30), mel(8000), 130) / 2595) - 1)
tones = waves(low, 1024, 160, 512, len(low) // 160 + 1) @ filters(16000, 1024, 128, edges).T
tones = save("tones", np.log(np.maximum(tones, 1e-5)))
top = 15 + math.log(8) / (math.log(6.4) / 27)
at = np.linspace(0, top, 82)
edges = np.where(at < 15, at * 200 / 3, 1000 * np.exp((at - 15) * math.log(6.4) / 27))
said = waves(low, 400, 160, 200, len(low) // 160) ** 2 @ filters(16000, 400, 80, edges).T
said = np.log10(np.maximum(said, 1e-10))
said = save("words", (np.maximum(said, said.max() - 8) + 4) / 4)

name = "model-svc.pt" if os.path.exists(os.path.join(folder, "model-svc.pt")) else "model-svc-mf.pt"
M = Torch(name)
own = np.sqrt(waves(high, 1920, 480, 720, rows) ** 2 + 1e-9) @ M("mel.model.mel_basis").T
own = save("paints", (np.log(np.maximum(own, 1e-5)) + 4.92) / math.sqrt(8.14))

# ── The height ─────────────────────────────────────────────────────────────
P = Torch("rmvpe.pt")
def batch(name, x): return (x - P(name + ".running_mean")) / np.sqrt(P(name + ".running_var") + F(1e-5)) * P(name + ".weight") + P(name + ".bias")
def picture(name, x, bias=False):
    """x[high][wide][in], 3x3 places."""
    w = P(name + ".weight")
    y = np.pad(x, ((1, 1), (1, 1), (0, 0)))
    y = sum(y[a:a + x.shape[0], b:b + x.shape[1]] @ w[:, :, a, b].T for a in range(3) for b in range(3))
    return y + P(name + ".bias") if bias else y
def block(own, x):
    y = np.maximum(0, batch(own + "conv.1", picture(own + "conv.0", x)))
    y = np.maximum(0, batch(own + "conv.4", picture(own + "conv.3", y)))
    if own + "shortcut.weight" in P: x = x @ P(own + "shortcut.weight")[:, :, 0, 0].T + P(own + "shortcut.bias")
    return x + y
n = len(tones)
x = np.pad(tones, ((0, -n % 32), (0, 0)))[:, :, None]
x = batch("unet.encoder.bn", x)
kept = []
for i in range(5):
    for j in range(4): x = block(f"unet.encoder.layers.{i}.conv.{j}.", x)
    kept.append(x)
    x = (x[::2, ::2] + x[1::2, ::2] + x[::2, 1::2] + x[1::2, 1::2]) / 4
for i in range(4):
    for j in range(4): x = block(f"unet.intermediate.layers.{i}.conv.{j}.", x)
for i in range(5):
    w = P(f"unet.decoder.layers.{i}.conv1.0.weight")
    a, b, _ = x.shape
    y = np.zeros((2 * a + 2, 2 * b + 2, w.shape[1]), F)
    for p in range(3):
        for q in range(3): y[p:p + 2 * a:2, q:q + 2 * b:2] += x @ w[:, :, p, q]
    y = np.maximum(0, batch(f"unet.decoder.layers.{i}.conv1.1", y[1:2 * a + 1, 1:2 * b + 1]))
    x = np.concatenate([y, kept.pop()], 2)
    for j in range(4): x = block(f"unet.decoder.layers.{i}.conv2.{j}.", x)
x = save("seen", picture("cnn", x, True).transpose(0, 2, 1).reshape(len(x), 384))
def along(x, end):
    a, b = P("fc.0.gru.weight_ih_l0" + end), P("fc.0.gru.weight_hh_l0" + end)
    c, d = P("fc.0.gru.bias_ih_l0" + end), P("fc.0.gru.bias_hh_l0" + end)
    last, all_ = np.zeros(256, F), []
    for row in x:
        p, q = (a @ row + c).reshape(3, 256), (b @ last + d).reshape(3, 256)
        r, z = 1 / (1 + np.exp(-(p + q)[:2]))
        last = (1 - z) * np.tanh(p[2] + r * q[2]) + z * last
        all_.append(last)
    return np.stack(all_)
x = np.concatenate([along(x, ""), along(x[::-1], "_reverse")[::-1]], 1)[:n]
x = 1 / (1 + np.exp(-linear(P, "fc.1", x).astype(np.float64)))
hz = []
for row in x:
    best = int(row.argmax())
    near = np.arange(max(0, best - 4), min(360, best + 5))
    hz.append(0 if row[best] <= 0.03 else 10 * 2 ** ((row[near] * (20 * near + 1997.3794084376191)).sum() / row[near].sum() / 1200))
hz = save("heights", np.array(hz))
print("heights in the middle:", hz[n // 2 - 2:n // 2 + 3])

# ── What is sung ───────────────────────────────────────────────────────────
W = Safe("whisper-base.safetensors")
def slide(T, name, x, places, step=1):
    w = T(name + ".weight")
    y = np.pad(x, ((places // 2, places // 2), (0, 0)))
    return sum(y[j:j + len(x)][::step] @ w[:, :, j].T for j in range(places)) + T(name + ".bias")
x = np.zeros((3000, 80), F)
x[:len(said)] = said
x = gelu(slide(W, "model.encoder.conv1", x, 3))
x = gelu(slide(W, "model.encoder.conv2", x, 3, 2)) + W("model.encoder.embed_positions.weight")
for i in range(6):
    own_ = f"model.encoder.layers.{i}."
    y = norm(W, own_ + "self_attn_layer_norm", x, 1e-5)
    q, k, v = (heads(linear(W, own_ + f"self_attn.{c}_proj", y, c != "k")) for c in "qkv")
    x = x + linear(W, own_ + "self_attn.out_proj", look(q, k, v))
    x = x + linear(W, own_ + "fc2", gelu(linear(W, own_ + "fc1", norm(W, own_ + "final_layer_norm", x, 1e-5))))
x = norm(W, "model.encoder.layer_norm", x, 1e-5)
content = np.zeros((rows + 4, 512), F)
content[:rows] = x[:rows]
save("content", content)

# ── The steps ──────────────────────────────────────────────────────────────
led, k, guidance = 10, 14, 2.0
net = "cfm_decoder.model.diff_estimator."
quick = net + "interval.weight" in M
steps = 4 if quick else 32
def pair(name, x): return linear(M, net + name + ".2", silu(linear(M, net + name + ".0", x)))
heard = save("in_heard", content[:led + k] + M("f0_encoder.weight")[np.arange(led + k) * 7 % 361])
given = linear(M, "cfm_decoder.model.cond_emb", heard)
save("given", pair("cond_mlp", given))
def wave(t):
    a = t * np.exp(-math.log(10000) * np.arange(512) / 511)
    return np.concatenate([np.sin(a), np.cos(a)]).astype(F)
def even(own, x, time):
    x = x.astype(np.float64)
    return (x / np.sqrt((x ** 2).mean(-1, keepdims=True) + 1e-6)).astype(F) * linear(M, own + ".to_weight", time)
def turn(x):
    a = np.arange(x.shape[1])[:, None] * 10000.0 ** (-np.arange(32) / 32)
    c, s = np.cos(a).astype(F), np.sin(a).astype(F)
    p, q = x[..., :32], x[..., 32:]
    return np.concatenate([p * c - q * s, q * c + p * s], -1)
def ask(x, step, given):
    time = pair("diff_step_mlp", wave(step / steps if quick else (step + 0.5) / steps)[None])
    if quick: time = time + (wave(1 / steps) - wave(0))[None] @ M(net + "interval.weight").T
    x = pair("mel_mlp", x) + pair("cond_mlp", given)
    for i in range(22):
        own_ = f"{net}layers.{i}."
        y = even(own_ + "input_layernorm", x, time)
        q, k_, v = (heads(linear(M, own_ + f"self_attn.{c}_proj", y, False)) for c in "qkv")
        x = x + linear(M, own_ + "self_attn.o_proj", look(turn(q), turn(k_), v), False)
        y = even(own_ + "post_attention_layernorm", x, time)
        x = x + linear(M, own_ + "mlp.down_proj", silu(linear(M, own_ + "mlp.gate_proj", y, False)) * linear(M, own_ + "mlp.up_proj", y, False), False)
    return pair("mel_out_mlp", even(net + "norm", x, time))
voice = own[:led]
x = save("in_noise", random.standard_normal((k, 128)))
def both(step): return ask(np.concatenate([voice, x]), step, given)[led:], ask(x, step, np.zeros((k, 1024), F))
a, b = both(0)
save("way_0", np.concatenate([a, b]))
if not quick:
    more = a + F(guidance) * (a - b)
    a = more * F(0.75 * a.std(ddof=1, dtype=np.float64) / more.std(ddof=1, dtype=np.float64) + 0.25)
save("next_0", x + a / F(steps))
save("way_1", np.concatenate(both(steps // 2 + 1)))

# ── The sound ──────────────────────────────────────────────────────────────
top = "vocoder.model.backbone."
n = 16
x = norm(M, top + "norm", slide(M, top + "embed", own[8:8 + n], 7), 1e-6)
for i in range(30):
    own_ = f"{top}convnext.{i}."
    w = M(own_ + "dwconv.weight")[:, 0]
    y = np.pad(x, ((3, 3), (0, 0)))
    y = sum(y[j:j + n] * w[:, j] for j in range(7)) + M(own_ + "dwconv.bias")
    x = x + M(own_ + "gamma") * linear(M, own_ + "pwconv2", gelu(linear(M, own_ + "pwconv1", norm(M, own_ + "norm", y, 1e-6))))
x = save("waves", linear(M, "vocoder.model.head.out", norm(M, top + "final_layer_norm", x, 1e-6))).astype(np.float64)
loud, begin = np.minimum(np.exp(x[:, :961]), 100), x[:, 961:]
frames = np.fft.irfft(loud * np.exp(1j * begin), 1920, axis=1)
window = 0.5 - 0.5 * np.cos(2 * np.pi * np.arange(1920) / 1920)
total, over = np.zeros((2, (n - 1) * 480 + 1920))
for r in range(n):
    total[r * 480:][:1920] += frames[r] * window
    over[r * 480:][:1920] += window ** 2
save("sound", total[720:-720] / over[720:-720])
