"""Numbers to compare the engine that changes voices with, made with numpy
alone from the model's own file:

    python tools/voices_reference.py MODEL_FOLDER OUT_FOLDER

It needs Python 3.10 or later and numpy, about 2 GB of memory and a minute.
MODEL_FOLDER holds s3gen.safetensors of ResembleAI/chatterbox.

The way of the calculation follows Chatterbox (MIT License, Copyright (c) 2025
Resemble AI) and what it is made of: CosyVoice's flow, decoder and vocoder
(Apache-2.0, Copyright (c) 2024 Alibaba Inc, authors: Xiang Lyu, Zhihao Du,
Kai Hu), S3Tokenizer (Apache-2.0, Mddct: Dinghao Zhou), CAM++ in FunASR's
version (MIT License, Copyright FunASR) and Matcha-TTS (MIT License, Copyright
(c) 2023 Shivam Mehta); mel filters as librosa makes them (ISC License) and
Kaldi's filter bank as in torchaudio (BSD-2-Clause). Written anew here, in
32-bit numbers. What Chatterbox takes from chance (the noise in the vocoder's
tone, where its overtones begin) is zero here, as the check asks of the
engine.

What goes in is saved too ("in_..."), so that both work on the same."""
import json, math, os, sys
import numpy as np

folder, out = sys.argv[1], sys.argv[2]
os.makedirs(out, exist_ok=True)
random = np.random.default_rng(7)
F = np.float32

def save(name, x):
    x = np.ascontiguousarray(x, F)
    assert np.isfinite(x).all(), name
    x.tofile(os.path.join(out, name + ".f32"))
    print(name, x.shape, "length %.4f" % float(np.sqrt((x.astype(np.float64) ** 2).sum())), flush=True)
    return x

# ── The file ───────────────────────────────────────────────────────────────
raw = np.memmap(os.path.join(folder, "s3gen.safetensors"), np.uint8, "r")
size = int(raw[:8].view("<u8")[0])
head = json.loads(bytes(raw[8:8 + size]))
def T(name):
    t = head[name]
    assert t["dtype"] == "F32", name
    a, b = t["data_offsets"]
    return np.frombuffer(raw[8 + size + a:8 + size + b], "<f4").reshape(t["shape"])
def maybe(name): return T(name) if name in head else None
def wound(name):
    """A direction and a length for each first index."""
    g, v = T(name + ".parametrizations.weight.original0"), T(name + ".parametrizations.weight.original1")
    return g * v / np.sqrt((v.astype(np.float64) ** 2).sum((1, 2), keepdims=True)).astype(F)

# ── Layers; sound is [time][channel] ───────────────────────────────────────
def conv(x, w, b=None, stride=1, before=0, after=0, apart=1):
    n, c, k = w.shape
    x = np.concatenate([np.zeros((before, c), F), x, np.zeros((after, c), F)])
    made = (len(x) - apart * (k - 1) - 1) // stride + 1
    at = np.arange(made)[:, None] * stride + np.arange(k) * apart
    y = x[at].reshape(made, k * c) @ w.transpose(0, 2, 1).reshape(n, k * c).T
    return y if b is None else y + b
def spread(x, w, b, stride, cut):
    """A transposed convolution, weights [in][out][place]."""
    n, c, k = w.shape
    y = np.zeros(((len(x) - 1) * stride + k, c), F)
    for r in range(len(x)): y[r * stride:r * stride + k] += np.tensordot(x[r], w, 1).T
    return y[cut:len(y) - cut] + b
def linear(x, name):
    y = x @ T(name + ".weight").T
    b = maybe(name + ".bias")
    return y if b is None else y + b
def norm(x, name, e=1e-5):
    m = x.mean(-1, keepdims=True)
    v = ((x - m) ** 2).mean(-1, keepdims=True)
    return (x - m) / np.sqrt(v + F(e)) * T(name + ".weight") + T(name + ".bias")
def batch(x, name):
    y = (x - T(name + ".running_mean")) / np.sqrt(T(name + ".running_var") + F(1e-5))
    return y * T(name + ".weight") + T(name + ".bias") if name + ".weight" in head else y
erf = np.vectorize(math.erf, otypes=[np.float64])
def gelu(x): return (x * (0.5 * (1 + erf(x.astype(np.float64) / math.sqrt(2))))).astype(F)
def silu(x): return x / (1 + np.exp(-x))
def mish(x): return x * np.tanh(np.logaddexp(F(0), x))
def relu(x): return np.maximum(x, 0)
def leaky(x, s): return np.where(x < 0, x * F(s), x)
def elu(x): return np.where(x < 0, np.expm1(np.minimum(x, 0)), x)
def shares(x):
    x = np.exp(x - x.max(-1, keepdims=True))
    return x / x.sum(-1, keepdims=True)
def heads(x, n): return x.reshape(len(x), n, -1).transpose(1, 0, 2)
def joined(x): return x.transpose(1, 0, 2).reshape(x.shape[1], -1)
def attend(q, k, v): return joined(shares(q @ k.transpose(0, 2, 1) / F(math.sqrt(q.shape[-1]))) @ v)

# ── A sound like a voice: a gliding tone with overtones, and hisses ────────
def voice(rate, seconds):
    t = np.arange(int(rate * seconds)) / rate
    hz = 140 + 40 * np.sin(2 * np.pi * 0.7 * t) + 15 * np.sin(2 * np.pi * 2.3 * t)
    turns = np.cumsum(hz) / rate
    x = np.zeros_like(t)
    for i in range(1, 25):
        place = i * hz
        loud = np.exp(-((place - (600 + 250 * np.sin(2 * np.pi * 1.1 * t))) / 300) ** 2) + 0.6 * np.exp(-((place - (1700 + 500 * np.sin(2 * np.pi * 0.9 * t + 1))) / 400) ** 2) + 0.05
        x += loud * np.sin(2 * np.pi * i * turns)
    speaks = np.clip(np.sin(2 * np.pi * 1.6 * t) * 4 + 2.5, 0, 1)
    hiss = np.clip(-np.sin(2 * np.pi * 1.6 * t) * 4 - 2, 0, 1)
    x = 0.12 * x * speaks + 0.03 * hiss * random.standard_normal(len(t)) + 0.0005 * random.standard_normal(len(t))
    return x.astype(F)
low = save("in_low", voice(16000, 4))
high = save("in_high", voice(24000, 2.4))

# ── Rows of loudness by pitch ──────────────────────────────────────────────
def windows(x, size, hop, count): return x[np.arange(count)[:, None] * hop + np.arange(size)]
def hann(n): return 0.5 - 0.5 * np.cos(2 * np.pi * np.arange(n) / n)

p = np.abs(np.fft.rfft(windows(np.pad(low.astype(np.float64), 200, "reflect"), 400, 160, len(low) // 160) * hann(400))) ** 2
y = np.log10(np.maximum(p @ T("tokenizer._mel_filters").T.astype(np.float64), 1e-10))
listener_rows = save("listener_rows", (np.maximum(y, y.max() - 8) + 4) / 4)

def slaney(f): return np.where(f < 1000, f * 3 / 200, 15 + np.log(np.maximum(f, 1) / 1000) * 27 / math.log(6.4))
def back(m): return np.where(m < 15, m * 200 / 3, 1000 * np.exp((m - 15) * math.log(6.4) / 27))
edges = back(np.linspace(0, float(slaney(np.array(8000.0))), 82))
bins = np.arange(961) * 24000 / 1920
filters = np.stack([np.maximum(0, np.minimum((bins - a) / (b - a), (c - bins) / (c - b))) * 2 / (c - a) for a, b, c in zip(edges, edges[1:], edges[2:])])
p = np.abs(np.fft.rfft(windows(np.pad(high.astype(np.float64), 720, "reflect"), 1920, 480, len(high) // 480) * hann(1920)))
painter_rows = save("painter_rows", np.log(np.maximum(np.sqrt(p ** 2 + 1e-9) @ filters.T, 1e-5)))

x = windows(low.astype(np.float64), 400, 160, 1 + (len(low) - 400) // 160)
x = x - x.mean(1, keepdims=True)
x = x - 0.97 * np.concatenate([x[:, :1], x[:, :-1]], 1)
x = x * (0.5 - 0.5 * np.cos(2 * np.pi * np.arange(400) / 399)) ** 0.85
p = np.abs(np.fft.rfft(x, 512)) ** 2
def kaldi(f): return 1127 * np.log(1 + f / 700)
first, last = kaldi(20.0), kaldi(8000.0)
step = (last - first) / 81
mel = kaldi(np.arange(256) * 16000 / 512)
filters = np.stack([np.maximum(0, np.minimum((mel - a) / step, (a + 2 * step - mel) / step)) for a in first + np.arange(80) * step])
y = np.log(np.maximum(p[:, :256] @ filters.T, 1.1920928955078125e-07))
likeness_rows = save("likeness_rows", y - y.mean(0))

# ── What is said ───────────────────────────────────────────────────────────
def listen(x):
    e = "tokenizer.encoder."
    for c in ("conv1", "conv2"): x = gelu(conv(x, T(e + c + ".weight"), T(e + c + ".bias"), 2, 1, 1))
    n = len(x)
    angle = np.arange(n)[:, None] * 10000.0 ** (-np.arange(32) / 32)
    c, s = np.cos(angle).astype(F), np.sin(angle).astype(F)
    def turn(y):
        a, b = y[..., :32], y[..., 32:]
        return np.concatenate([a * c - b * s, b * c + a * s], -1)
    for i in range(6):
        b = e + f"blocks.{i}."
        y = norm(x, b + "attn_ln")
        q, k, v = (linear(y, b + "attn." + w) for w in ("query", "key", "value"))
        w = T(b + "attn.fsmn_block.weight")[:, 0]
        padded = np.pad(v, ((15, 15), (0, 0)))
        memory = v + sum(padded[j:j + n] * w[:, j] for j in range(31))
        x = x + linear(attend(turn(heads(q, 20)), turn(heads(k, 20)), heads(v, 20)), b + "attn.out") + memory
        x = x + linear(gelu(linear(norm(x, b + "mlp_ln"), b + "mlp.0")), b + "mlp.2")
    return linear(x, "tokenizer.quantizer._codebook.project_down")
values = save("listener_values", listen(listener_rows))
numbers = ((np.round(np.tanh(values) * F(0.9990000128746033)) + 1) @ 3.0 ** np.arange(8)).astype(int)
save("listener_numbers", numbers)

# ── Who says it ────────────────────────────────────────────────────────────
def picture(x, name, norm_name, step=1):
    """x[high][time][channel], neighbours all around."""
    w = T(name + ".weight")
    side = w.shape[2]
    h, t, c = x.shape
    q = np.pad(x, ((side // 2,) * 2, (side // 2,) * 2, (0, 0)))
    y = 0
    for i in range(side):
        for j in range(side): y = y + q[i:i + h:step, j:j + t] @ w[:, :, i, j].T
    return batch(y, norm_name)
def know(rows):
    h = "speaker_encoder.head."
    x = relu(picture(rows.T[:, :, None], h + "conv1", h + "bn1"))
    for layer in (1, 2):
        for i in (0, 1):
            b, step = h + f"layer{layer}.{i}.", 2 - i
            y = picture(relu(picture(x, b + "conv1", b + "bn1", step)), b + "conv2", b + "bn2")
            x = relu(y + (picture(x, b + "shortcut.0", b + "shortcut.1", step) if i == 0 else x))
    x = relu(picture(x, h + "conv2", h + "bn2", 2))
    x = x.transpose(1, 2, 0).reshape(x.shape[1], -1)
    b = "speaker_encoder.xvector."
    x = relu(batch(conv(x, T(b + "tdnn.linear.weight"), None, 2, 2, 2), b + "tdnn.nonlinear.batchnorm"))
    for block, (count, apart) in enumerate(((12, 1), (24, 2), (16, 2)), 1):
        for i in range(1, count + 1):
            l = b + f"block{block}.tdnnd{i}."
            y = conv(relu(batch(x, l + "nonlinear1.batchnorm")), T(l + "linear1.weight"))
            y = relu(batch(y, l + "nonlinear2.batchnorm"))
            z = conv(y, T(l + "cam_layer.linear_local.weight"), None, 1, apart, apart, apart)
            around = np.concatenate([np.repeat(y[a:a + 100].mean(0, keepdims=True), len(y[a:a + 100]), 0) for a in range(0, len(y), 100)])
            m = relu(conv(y.mean(0) + around, T(l + "cam_layer.linear1.weight"), T(l + "cam_layer.linear1.bias")))
            m = conv(m, T(l + "cam_layer.linear2.weight"), T(l + "cam_layer.linear2.bias"))
            x = np.concatenate([x, z / (1 + np.exp(-m))], 1)
        l = b + f"transit{block}."
        x = conv(relu(batch(x, l + "nonlinear.batchnorm")), T(l + "linear.weight"))
    x = relu(batch(x, b + "out_nonlinear.batchnorm"))
    x = np.concatenate([x.mean(0), x.std(0, ddof=1)])[None]
    w = T(b + "dense.linear.weight")
    return batch(x @ w.reshape(w.shape[0], -1).T, b + "dense.nonlinear.batchnorm")[0]
likeness = save("likeness", know(likeness_rows))
colour = save("colour", linear((likeness / np.linalg.norm(likeness))[None], "flow.spk_embed_affine_layer")[0])
save("in_colour", colour)

# ── The rough picture ──────────────────────────────────────────────────────
def read(numbers, after=0):
    e = "flow.encoder."
    def enter(x, name): return norm(linear(x, name + ".out.0"), name + ".out.1") * F(math.sqrt(512))
    def layer(x, l):
        n = len(x)
        far = np.arange(n - 1, -n, -1)[:, None] * np.exp(-np.arange(0, 512, 2) * math.log(10000) / 512)
        waves = np.empty((2 * n - 1, 512), F)
        waves[:, 0::2], waves[:, 1::2] = np.sin(far), np.cos(far)
        y = norm(x, l + "norm_mha", 1e-12)
        q, k, v = (heads(linear(y, l + "self_attn.linear_" + w), 8) for w in "qkv")
        p = heads(linear(waves, l + "self_attn.linear_pos"), 8)
        u, w = (T(l + "self_attn.pos_bias_" + c)[:, None] for c in "uv")
        near = (q + u) @ k.transpose(0, 2, 1)
        away = (q + w) @ p.transpose(0, 2, 1)
        # the row of a distance i - j is n - 1 - (i - j)
        away = np.take_along_axis(away, (n - 1 - np.arange(n)[:, None] + np.arange(n))[None].repeat(8, 0), 2)
        x = x + linear(joined(shares((near + away) / 8) @ v), l + "self_attn.linear_out")
        y = norm(x, l + "norm_ff", 1e-12)
        return x + linear(silu(linear(y, l + "feed_forward.w_1")), l + "feed_forward.w_2")
    x = enter(T("flow.input_embedding.weight")[numbers], e + "embed")
    l = e + "pre_lookahead_layer."
    y = leaky(conv(x, T(l + "conv1.weight"), T(l + "conv1.bias"), 1, 0, 3), 0.01)
    x = x + conv(y, T(l + "conv2.weight"), T(l + "conv2.bias"), 1, 2)
    for i in range(6): x = layer(x, e + f"encoders.{i}.")
    x = conv(np.repeat(x, 2, 0), T(e + "up_layer.conv.weight"), T(e + "up_layer.conv.bias"), 1, 4)
    x = enter(x, e + "up_embed")
    for i in range(4): x = layer(x, e + f"up_encoders.{i}.")
    return linear(norm(x, e + "after_norm"), "flow.encoder_proj")[:len(x) - 2 * after]
save("in_numbers", numbers)
rough = save("rough", read(numbers))
save("rough_ahead", read(numbers, 3))

# ── The painter ────────────────────────────────────────────────────────────
def paint_way(x, rough, colour, there, t):
    e = "flow.decoder.estimator."
    angle = 1000 * t * np.exp(-np.arange(160) * math.log(10000) / 159)
    when = np.concatenate([np.sin(angle), np.cos(angle)]).astype(F)[None]
    when = linear(silu(linear(when, e + "time_mlp.linear_1")), e + "time_mlp.linear_2")
    def turn(x, name): return mish(norm(conv(x, T(name + "0.weight"), T(name + "0.bias"), 1, 2), name + "2"))
    def stage(x, name):
        b = e + name + ".0."
        y = turn(x, b + "block1.block.") + linear(mish(when), b + "mlp.1")
        x = turn(y, b + "block2.block.") + conv(x, T(b + "res_conv.weight"), T(b + "res_conv.bias"))
        for i in range(4):
            b = e + name + f".1.{i}."
            y = norm(x, b + "norm1")
            q, k, v = (heads(linear(y, b + "attn1.to_" + w), 8) for w in "qkv")
            x = x + linear(attend(q, k, v), b + "attn1.to_out.0")
            x = x + linear(gelu(linear(norm(x, b + "norm3"), b + "ff.net.0.proj")), b + "ff.net.2")
        return x
    x = np.concatenate([x, rough, np.broadcast_to(colour, x.shape), there], 1)
    early = stage(x, "down_blocks.0")
    x = conv(early, T(e + "down_blocks.0.2.weight"), T(e + "down_blocks.0.2.bias"), 1, 2)
    for i in range(12): x = stage(x, f"mid_blocks.{i}")
    x = stage(np.concatenate([x, early], 1), "up_blocks.0")
    x = conv(x, T(e + "up_blocks.0.2.weight"), T(e + "up_blocks.0.2.bias"), 1, 2)
    x = turn(x, e + "final_block.block.")
    return conv(x, T(e + "final_proj.weight"), T(e + "final_proj.bias"))
def paint(x, steps, guidance, similarity=1, clarity=1):
    when = 1 - np.cos(np.arange(steps + 1) / steps * math.pi / 2)
    none = np.zeros_like(rough)
    for a, b in zip(when, when[1:]):
        y = paint_way(x, rough, colour, there, a)
        if guidance:
            # From nothing to the words in everybody's voice, and from there
            # to this voice; with 1 and 1 the middle falls out.
            nothing = paint_way(x, none, none[0], none, a)
            middle = paint_way(x, rough, plain, none, a) if similarity != clarity else nothing
            y = y + F(guidance) * (F(similarity) * (y - middle) + F(clarity) * (middle - nothing))
        x = x + F(b - a) * y
    return x
there = np.zeros_like(rough)
there[:60] = save("in_there", painter_rows[:60])
noise = save("in_noise", random.standard_normal(rough.shape))
save("painted_once", paint(noise, 1, 0))
save("painted", paint(noise, 3, 0.7))
# (what the layer gives for a voice of zeros, the mean of all)
plain = T("flow.spk_embed_affine_layer.bias")
save("painted_apart", paint(noise, 3, 0.7, 1.5, 0.5))

# ── Sound ──────────────────────────────────────────────────────────────────
rows = save("in_rows", painter_rows[20:60])
e = "mel2wav."
x = rows
for i in range(0, 10, 2):
    c = e + f"f0_predictor.condnet.{i}"
    x = elu(conv(x, wound(c), T(c + ".bias"), 1, 1, 1))
save("pitch", np.abs(linear(x, e + "f0_predictor.classifier"))[:, 0])

hz = 150 + 50 * np.sin(np.arange(40) / 6)
hz[25:31] = 4
hz = save("in_hz", hz)
each = np.repeat(hz.astype(np.float64), 480)
turns = np.cumsum(each / 24000)
tones = 0.1 * np.sin(2 * np.pi * ((turns[:, None] * np.arange(1, 10)) % 1)) * (each > 10)[:, None]
tone = save("tone", np.tanh(tones.astype(F) @ T(e + "m_source.l_linear.weight")[0] + T(e + "m_source.l_linear.bias")))

def speak(x, tone):
    p = np.fft.rfft(windows(np.pad(tone.astype(np.float64), 8, "reflect"), 16, 4, len(tone) // 4 + 1) * hann(16))
    short = np.concatenate([p.real, p.imag], 1).astype(F)
    def block(x, name):
        for i, apart in enumerate((1, 3, 5)):
            y = x
            for half, d in ((1, apart), (2, 1)):
                a = T(name + f".activations{half}.{i}.alpha")
                y = y + np.sin(y * a) ** 2 / (a + F(1e-9))
                w = wound(name + f".convs{half}.{i}")
                pad = w.shape[2] // 2 * d
                y = conv(y, w, T(name + f".convs{half}.{i}.bias"), 1, pad, pad, d)
            x = x + y
        return x
    x = conv(x, wound(e + "conv_pre"), T(e + "conv_pre.bias"), 1, 3, 3)
    for i, (step, size, down) in enumerate(((8, 16, 15), (5, 11, 3), (3, 7, 1))):
        x = spread(leaky(x, 0.1), wound(e + f"ups.{i}"), T(e + f"ups.{i}.bias"), step, (size - step) // 2)
        if i == 2: x = np.concatenate([x[1:2], x])
        w = T(e + f"source_downs.{i}.weight")
        pad = 0 if down == 1 else down // 2
        x = x + block(conv(short, w, T(e + f"source_downs.{i}.bias"), down, pad, pad), e + f"source_resblocks.{i}")
        x = sum(block(x, e + f"resblocks.{3 * i + k}") for k in range(3)) / F(3)
    x = conv(leaky(x, 0.01), wound(e + "conv_post"), T(e + "conv_post.bias"), 1, 3, 3).astype(np.float64)
    loud, angle = np.minimum(np.exp(x[:, :9]), 100), np.sin(x[:, 9:])
    # numpy takes the real part alone of the first and the last, as torch does
    pieces = np.fft.irfft(loud * np.exp(1j * angle), 16) * hann(16)
    y, whole = np.zeros(len(x) * 4 + 12), np.zeros(len(x) * 4 + 12)
    for i, q in enumerate(pieces):
        y[4 * i:4 * i + 16] += q
        whole[4 * i:4 * i + 16] += hann(16) ** 2
    return np.clip((y[8:8 + len(tone)] / whole[8:8 + len(tone)]), -0.99, 0.99)
save("sound", speak(rows, tone))
print("done")
