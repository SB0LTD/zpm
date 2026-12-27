"""Numbers to compare the engine for voices of RVC with, made with numpy
alone from the model's own files:

    python -I tools/rvc_reference.py MODEL_FOLDER VOICE.pth OUT_FOLDER
    python -I tools/rvc_reference.py --make VOICE.pth [48k|40k|32k] [v1|v2] [nopitch]

The second makes a voice to compare with instead of a real one: random
numbers of a sensible size, always the same ones, in the layout of the files
that RVC writes, for each of its forms (48k and v2 if nothing is said), and
an index beside it. It is nobody's voice and says nothing.

It needs Python 3.10 or later and numpy, about 1 GB of memory and a minute.
MODEL_FOLDER holds pytorch_model.bin of lengyue233/content-vec-best as
content-vec-best.bin. VOICE.pth is a voice that RVC has written, one of its
pretrained generators, or a made one. An index beside it that has the
voice's name in its own (added_..._VOICE_v2.index) is compared as well, and
copied to OUT_FOLDER/voice.index for rvc_check.

The way of the calculation follows RVC's own program (MIT License, Copyright
(c) 2023 liujing04, 源文雨, Ftps: infer/vc/pipeline.py, infer/module), VITS
(MIT License, Copyright (c) 2021 Jaehyeon Kim), HiFi-GAN (MIT License,
Copyright (c) 2020 Jungil Kong) and transformers' HuBERT (Apache-2.0).
Written anew here, in 32-bit numbers. The pitch is that of
singing_reference.py and is not made again. The layout of an index is that
of faiss 1.7.4 (MIT License, Copyright (c) Facebook, Inc. and its
affiliates).

Nothing in the files is run: the table of names is read with a reader that
knows only what a list of tensors needs. What goes in is saved too
("in_...")."""
import collections, glob, io, math, os, pickle, shutil, struct, sys, types, zipfile
import numpy as np

F = np.float32
# Of a form: samples a second, how long the filters of its stages are, and
# how many times finer each stage is.
forms = {
    ("40k", "v1"): (40000, [16, 16, 4, 4], [10, 10, 2, 2]),
    ("40k", "v2"): (40000, [16, 16, 4, 4], [10, 10, 2, 2]),
    ("48k", "v1"): (48000, [16, 16, 4, 4, 4], [10, 6, 2, 2, 2]),
    ("48k", "v2"): (48000, [24, 20, 4, 4], [12, 10, 2, 2]),
    ("32k", "v1"): (32000, [16, 16, 4, 4, 4], [10, 4, 2, 2, 2]),
    ("32k", "v2"): (32000, [20, 16, 4, 4], [10, 8, 2, 2]),
}

# ── A made voice ───────────────────────────────────────────────────────────
def layout(reach, steps, wide, pitched):
    """The tensors in the order of RVC's files: name, shape, how large the
    numbers are, and around what. The sizes keep what goes through the
    network at a length of about one."""
    def plain(name, *shape, size, bias=True):
        yield name + ".weight", shape, size, 0
        if bias: yield name + ".bias", shape[:1], 0.05, 0
    def wound(name, first, *rest, gain, bias):
        yield name + ".bias", (bias,), 0.05, 0
        yield name + ".weight_g", (first, 1, 1), 0.1 * gain, gain
        yield name + ".weight_v", (first, *rest), 0.05, 0
    def norm(name):
        yield name + ".gamma", (192,), 0.1, 1
        yield name + ".beta", (192,), 0.1, 0
    yield from plain("enc_p.emb_phone", 192, wide, size=wide ** -0.5)
    if pitched: yield "enc_p.emb_pitch.weight", (256, 192), 0.3, 0
    own = "enc_p.encoder."
    for i in range(6):
        yield own + f"attn_layers.{i}.emb_rel_k", (1, 21, 96), 0.5, 0
        yield own + f"attn_layers.{i}.emb_rel_v", (1, 21, 96), 0.2, 0
        for c in "qkvo": yield from plain(own + f"attn_layers.{i}.conv_{c}", 192, 192, 1, size=192 ** -0.5)
    for i in range(6): yield from norm(own + f"norm_layers_1.{i}")
    for i in range(6):
        yield from plain(own + f"ffn_layers.{i}.conv_1", 768, 192, 3, size=(192 * 3) ** -0.5)
        yield from plain(own + f"ffn_layers.{i}.conv_2", 192, 768, 3, size=(768 * 3 / 2) ** -0.5)
    for i in range(6): yield from norm(own + f"norm_layers_2.{i}")
    yield from plain("enc_p.proj", 384, 192, 1, size=192 ** -0.5)

    wides = [512 >> i for i in range(len(steps) + 1)]
    if pitched:
        yield "dec.m_source.l_linear.weight", (1, 1), 0, 1.1
        yield "dec.m_source.l_linear.bias", (1,), 0, 0.01
        for i, c in enumerate(wides[1:]):
            rest = math.prod(steps[i + 1:])
            k = 1 if rest == 1 else 2 * rest
            yield from plain(f"dec.noise_convs.{i}", c, 1, k, size=4 * k ** -0.5)
    yield from plain("dec.conv_pre", 512, 192, 7, size=(192 * 7) ** -0.5)
    for i, (k, step) in enumerate(zip(reach, steps)):
        yield from wound(f"dec.ups.{i}", wides[i], wides[i + 1], k, gain=step ** 0.5, bias=wides[i + 1])
    for i, c in enumerate(wides[1:]):
        for b, k in enumerate((3, 7, 11)):
            for form in (1, 2):
                for j in range(3): yield from wound(f"dec.resblocks.{3 * i + b}.convs{form}.{j}", c, c, k, gain=0.8, bias=c)
    yield from plain("dec.conv_post", 1, wides[-1], 7, size=0.3 * (wides[-1] * 7) ** -0.5, bias=False)
    yield from plain("dec.cond", 512, 256, 1, size=1 / 16)
    for n in (0, 2, 4, 6):
        own = f"flow.flows.{n}."
        yield from plain(own + "pre", 192, 96, 1, size=96 ** -0.5)
        for i in range(3): yield from wound(own + f"enc.in_layers.{i}", 384, 192, 5, gain=1, bias=384)
        for i in range(3):
            to = 384 if i < 2 else 192
            yield from wound(own + f"enc.res_skip_layers.{i}", to, 192, 1, gain=1, bias=to)
        yield from wound(own + "enc.cond_layer", 1152, 256, 1, gain=1, bias=1152)
        yield from plain(own + "post", 96, 192, 1, size=192 ** -0.5)
    yield "emb_g.weight", (109, 256), 0.5, 0

def pack(path, about, tensors):
    """What torch.save would write, without torch. `about` goes beside the
    table "weight"; tensors: name, shape, numbers of 16 bits as bytes."""
    # The two names that a table of tensors is written with. Python looks
    # whether they are there before it writes them down.
    home, inner = types.ModuleType("torch"), types.ModuleType("torch._utils")
    class HalfStorage: pass
    def _rebuild_tensor_v2(): pass
    for x, at in ((HalfStorage, home), (_rebuild_tensor_v2, inner)):
        x.__module__, x.__qualname__ = at.__name__, x.__name__
        setattr(at, x.__name__, x)
    sys.modules.update({"torch": home, "torch._utils": inner})
    class Storage:
        def __init__(self, key, n): self.key, self.n = key, n
    class Tensor:
        def __init__(self, storage, shape): self.storage, self.shape = storage, shape
        def __reduce__(self):
            steps = tuple(math.prod(self.shape[i + 1:]) for i in range(len(self.shape)))
            return _rebuild_tensor_v2, (self.storage, 0, tuple(self.shape), steps, False, collections.OrderedDict())
    class Writer(pickle.Pickler):
        def persistent_id(self, x):
            if isinstance(x, Storage): return "storage", HalfStorage, x.key, "cpu", x.n

    root = os.path.splitext(os.path.basename(path))[0]
    with zipfile.ZipFile(path, "x", zipfile.ZIP_STORED) as z:
        def part(name, data):
            i = zipfile.ZipInfo(f"{root}/{name}", (1980, 1, 1, 0, 0, 0))
            # The numbers begin at a multiple of 64 bytes, as torch has it.
            head = z.start_dir + 30 + len(i.filename.encode()) + 4
            fill = -head % 64
            i.extra = b"FB" + struct.pack("<H", fill) + b"Z" * fill
            z.writestr(i, data)
        weight, numbers = {}, []
        for key, (name, shape, data) in enumerate(tensors):
            assert len(data) == 2 * math.prod(shape), name
            weight[name] = Tensor(Storage(str(key), len(data) // 2), shape)
            numbers.append(data)
        words = io.BytesIO()
        Writer(words, 2).dump(collections.OrderedDict([("weight", weight), *about.items()]))
        part("data.pkl", words.getvalue())
        part("byteorder", b"little")
        for key, data in enumerate(numbers): part(f"data/{key}", data)
        part("version", b"3\n")

def make(path, *words):
    rate, version, pitched = "48k", "v2", True
    for w in words:
        if w in ("48k", "40k", "32k"): rate = w
        elif w in ("v1", "v2"): version = w
        elif w == "nopitch": pitched = False
        else: sys.exit(f"--make knows 48k, 40k, 32k, v1, v2 and nopitch, but not {w}")
    if not path.endswith(".pth"): sys.exit("the name of a voice ends in .pth")
    if os.path.exists(path): sys.exit(f"{path} is there already and stays as it is")
    hz, reach, steps = forms[rate, version]
    wide = 768 if version == "v2" else 256
    chance = np.random.default_rng(20)
    def tensors():
        for name, shape, size, around in layout(reach, steps, wide, pitched):
            x = chance.standard_normal(shape, F) * F(size) + F(around)
            # The second half says how far to stray: e to the power of it.
            if name == "enc_p.proj.weight": x[192:] *= F(0.3)
            if name == "enc_p.proj.bias": x[192:] -= F(0.5)
            yield name, shape, x.astype("<f2").tobytes()
    about = {
        "config": [513 if hz == 32000 else 1025, 32, 192, 192, 768, 2, 6, 3, 0, "1", [3, 7, 11], [[1, 3, 5], [1, 3, 5], [1, 3, 5]], steps, 512, reach, 109, 256, hz],
        "info": "0epoch", "sr": rate, "f0": pitched, "version": version,
    }
    pack(path, about, tensors())
    # The index: rows around 16 middles. One list has none, one has fewer
    # than the eight that are mixed.
    sizes = [int(n) for n in chance.integers(9, 60, 16)]
    sizes[3], sizes[5] = 0, 5
    middles = chance.standard_normal((16, wide), F) * F(0.3)
    order = chance.permutation(sum(sizes)).astype("<i8")
    top = lambda n: struct.pack("<iqqqBi", wide, n, 1 << 20, 1 << 20, 1, 1)
    root = os.path.splitext(os.path.basename(path))[0]
    index = os.path.join(os.path.dirname(path), f"added_IVF16_Flat_nprobe_1_{root}_{version}.index")
    with open(index, "wb") as f:
        f.write(b"IwFl" + top(sum(sizes)) + struct.pack("<QQ", 16, 1))
        f.write(b"IxF2" + top(16) + struct.pack("<Q", 16 * wide) + middles.astype("<f4").tobytes())
        f.write(struct.pack("<BQ", 0, 0))
        f.write(b"ilar" + struct.pack("<QQ", 16, 4 * wide) + b"full" + struct.pack("<17Q", 16, *sizes))
        first = 0
        for middle, n in zip(middles, sizes):
            f.write((middle + chance.standard_normal((n, wide), F) * F(0.2)).astype("<f4").tobytes())
            f.write(np.sort(order[first:first + n]).tobytes())
            first += n
    print(f"made {path} ({rate}, {version}, {'with' if pitched else 'without'} pitch) and {index}")

if sys.argv[1:2] == ["--make"]:
    if len(sys.argv) < 3: sys.exit("--make VOICE.pth [48k|40k|32k] [v1|v2] [nopitch]")
    make(*sys.argv[2:])
    sys.exit()
if len(sys.argv) != 4: sys.exit("MODEL_FOLDER VOICE.pth OUT_FOLDER, or --make VOICE.pth [48k|40k|32k] [v1|v2] [nopitch]")
folder, voice, out = sys.argv[1:]
os.makedirs(out, exist_ok=True)
random = np.random.default_rng(7)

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
    def __init__(self, path):
        self.raw = np.memmap(path, np.uint8, "r")
        self.at = {}
        with zipfile.ZipFile(path) as z:
            for i in z.infolist():
                assert i.compress_type == 0
                a, b = struct.unpack("<HH", bytes(self.raw[i.header_offset + 26:i.header_offset + 30]))
                self.at[i.filename.split("/", 1)[1]] = i.header_offset + 30 + a + b
            table = next(n for n in z.namelist() if n.endswith("/data.pkl"))
            with z.open(table) as f: self.about = self.all = Names(f).load()
        for inner in ("weight", "model"):
            if isinstance(self.all.get(inner), dict): self.all = self.all[inner]
    def __contains__(self, name): return name in self.all
    def __call__(self, name):
        (kind, key), first, shape, steps = self.all[name]
        n, want = 1, []
        for k in shape[::-1]: want.insert(0, n); n *= k
        assert all(a == b or k == 1 for a, b, k in zip(steps, want, shape)), name
        size = np.dtype(kind).itemsize
        at = self.at["data/" + key] + first * size
        return np.array(self.raw[at:at + n * size]).view(kind).astype(F).reshape(shape)
    def wound(self, name, sides=(1, 2)):
        """A filter kept as a length and a direction, by the old or the new names."""
        g, v = (name + ".weight_g", name + ".weight_v") if name + ".weight_g" in self else (name + ".parametrizations.weight.original0", name + ".parametrizations.weight.original1")
        v = self(v).astype(np.float64)
        return (v * self(g) / np.sqrt((v ** 2).sum(sides, keepdims=True))).astype(F)

class Rows:
    """The index of a voice: lists of rows, each around a middle."""
    def __init__(self, path):
        raw, at = np.memmap(path, np.uint8, "r"), 0
        def get(kind, n=1):
            nonlocal at
            at += np.dtype(kind).itemsize * int(n)
            assert at <= len(raw)
            return raw[at - np.dtype(kind).itemsize * int(n):at].view(kind)
        def word(*x): assert bytes(get("u1", 4)) in x
        def top():
            wide, n, _, _, _, measure = get("<i4")[0], get("<i8")[0], get("<i8"), get("<i8"), get("u1"), get("<i4")[0]
            assert measure == 1
            return int(wide), int(n)
        word(b"IwFl")
        self.wide, n = top()
        lists, self.near = (int(x) for x in get("<u8", 2))
        word(b"IxF2", b"IxFl")
        assert top() == (self.wide, lists) and get("<u8")[0] == lists * self.wide
        self.middles = np.array(get("<f4", lists * self.wide)).reshape(lists, self.wide)
        # (RVC never asks for a table of where each row lies)
        assert get("u1")[0] == 0 and get("<u8")[0] == 0
        word(b"ilar")
        assert list(get("<u8", 2)) == [lists, 4 * self.wide]
        form, sizes = bytes(get("u1", 4)), np.array(get("<u8", get("<u8")[0]))
        assert form in (b"full", b"sprs")
        sizes = enumerate(sizes) if form == b"full" else sizes.reshape(-1, 2)
        self.lists = [np.zeros((0, self.wide), F)] * lists
        for i, k in sizes:
            self.lists[int(i)] = get("<f4", int(k) * self.wide).reshape(int(k), self.wide)
            get("<i8", k)
        assert sum(map(len, self.lists)) == n
    def blend(self, x, share):
        y = np.empty_like(x)
        for i, row in enumerate(x.astype(np.float64)):
            close = np.argsort(((self.middles - row) ** 2).sum(1), kind="stable")[:self.near]
            rows = np.concatenate([self.lists[j] for j in close]).astype(np.float64)
            far = ((rows - row) ** 2).sum(1)
            best = np.argsort(far, kind="stable")[:8]
            by = 1 / np.maximum(far[best], 1e-12) ** 2
            y[i] = share * (by @ rows[best] / by.sum()) + (1 - share) * row if len(best) else row
        return y

def linear(T, name, x): return x @ T(name + ".weight").reshape(-1, x.shape[1]).T + T(name + ".bias")
def even(x, scale, shift):
    x = x.astype(np.float64)
    m = x.mean(-1, keepdims=True)
    return ((x - m) / np.sqrt(((x - m) ** 2).mean(-1, keepdims=True) + 1e-5)).astype(F) * scale + shift
erf = np.vectorize(math.erf, otypes=[np.float64])
def gelu(x): return (x * (0.5 + 0.5 * erf(x / math.sqrt(2)))).astype(F)
def leaky(x, by): return np.where(x < 0, x * F(by), x)
def soft(x):
    x = np.exp(x - x.max(-1, keepdims=True))
    return x / x.sum(-1, keepdims=True)
def slide(x, w, around=0, step=1, apart=1):
    """x[time][in], w[out][in][place]."""
    k = w.shape[2]
    x = np.pad(x, ((around, around), (0, 0)))
    n = (len(x) - (k - 1) * apart - 1) // step + 1
    return sum(x[j * apart::step][:n] @ w[:, :, j].T for j in range(k))

# ── Before and after the networks ──────────────────────────────────────────
def buzz(rate, n, hz):
    t = np.arange(n) / rate
    turns = hz * t + 1.5 * np.sin(2 * np.pi * 5 * t) / 5
    return sum(np.sin(2 * np.pi * k * turns) / k for k in range(1, 25)) * 0.15 * (1 + 0.6 * np.sin(2 * np.pi * 2 * t))
low = save("in_low", buzz(16000, 16000, 220) + 0.003 * random.standard_normal(16000) + 0.05)
def butter(order, cut):
    """A high pass: the poles of the low one turned over, then moved to whole samples."""
    poles = -np.exp(1j * np.pi * np.arange(-order + 1, order, 2) / (2 * order))
    gain = 1 / np.prod(-poles)
    poles = 4 * math.tan(math.pi * cut / 2) / poles
    gain = (gain * 4.0 ** order / np.prod(4 - poles)).real
    return gain * np.poly(np.ones(order)), np.poly((4 + poles) / (4 - poles)).real
def along(b, a, x):
    state = np.cumsum(b[:0:-1])[::-1] * x[0]  # as if x[0] had been there for ever
    y = np.empty_like(x)
    for i, v in enumerate(x):
        y[i] = b[0] * v + state[0]
        state = b[1:] * v - a[1:] * y[i] + np.append(state[1:], 0)
    return y
b, a = butter(5, 48 / 8000)
x = low.astype(np.float64)
x = np.concatenate([2 * x[0] - x[18:0:-1], x, 2 * x[-1] - x[-2:-20:-1]])
clear = save("clear", along(b, a, along(b, a, x)[::-1])[::-1][18:-18])
loud = save("in_loud", buzz(48000, 48000, 330) * np.linspace(0.2, 1, 48000))
def loudness(x, half, n):
    x = np.pad(x.astype(np.float64), half)
    y = np.sqrt([(x[i:i + 2 * half] ** 2).mean() for i in range(0, len(x) - 2 * half + 1, half)])
    return np.interp((np.arange(n) + 0.5) * len(y) / n - 0.5, np.arange(len(y)), y)
save("louder", loud * loudness(low, 8000, 48000) ** 0.75 * np.maximum(loudness(loud, 24000, 48000), 1e-6) ** -0.75)

# ── What is said ───────────────────────────────────────────────────────────
H = Torch(os.path.join(folder, "content-vec-best.bin"))
x = clear[:, None]
for i, step in enumerate([5, 2, 2, 2, 2, 2, 2]):
    own = f"feature_extractor.conv_layers.{i}."
    x = slide(x, H(own + "conv.weight"), step=step)
    if i == 0: x = even(x.T, H(own + "layer_norm.weight")[:, None], H(own + "layer_norm.bias")[:, None]).T
    x = gelu(x)
x = linear(H, "feature_projection.projection", even(x, H("feature_projection.layer_norm.weight"), H("feature_projection.layer_norm.bias")))
w = H.wound("encoder.pos_conv_embed.conv", (0, 1))
y = np.concatenate([slide(x[:, g:g + 48], w[g:g + 48], 64)[:-1] for g in range(0, 768, 48)], 1) + H("encoder.pos_conv_embed.conv.bias")
def norm(name, x): return even(x, H(name + ".weight"), H(name + ".bias"))
x = norm("encoder.layer_norm", x + gelu(y))
for i in range(12):
    own = f"encoder.layers.{i}."
    q, k, v = (linear(H, own + f"attention.{c}_proj", x).reshape(len(x), 12, 64).transpose(1, 0, 2) for c in "qkv")
    y = (soft(q @ k.transpose(0, 2, 1) / F(8)) @ v).transpose(1, 0, 2).reshape(len(x), 768)
    x = norm(own + "layer_norm", x + linear(H, own + "attention.out_proj", y))
    x = norm(own + "final_layer_norm", x + linear(H, own + "feed_forward.output_dense", gelu(linear(H, own + "feed_forward.intermediate_dense", x))))
    if i == 8: early = save("early", linear(H, "final_proj", x))
said = save("said", x)

# ── To what the generator speaks ───────────────────────────────────────────
V = Torch(voice)
rows = 60
wide = V("enc_p.emb_phone.weight").shape[1]
told = save("in_told", np.repeat((said if wide == 768 else early)[:rows // 2], 2, 0))
pitched = "enc_p.emb_pitch.weight" in V
copy = os.path.join(out, "voice.index")
if os.path.exists(copy): os.remove(copy)
beside = glob.glob(os.path.join(glob.escape(os.path.dirname(voice)), f"added_*_{glob.escape(os.path.splitext(os.path.basename(voice))[0])}_v[12].index"))
if beside:
    print("the index", beside[0])
    like, chance = Rows(beside[0]), np.random.default_rng(8)
    assert like.wide == wide
    # Rows that were said, and some that are near those of the index: of its
    # longest list and of its shortest.
    some = sorted((x for x in like.lists if len(x)), key=len)
    near = [x[:6] + chance.standard_normal(x[:6].shape, F) * F(0.7 * x[:6].std()) for x in (some[-1], some[0])]
    plain = save("in_plain", np.concatenate([told[:16:2], *near]))
    save("mixed", like.blend(plain, 0.75))
    shutil.copyfile(beside[0], copy)
t = np.arange(rows) / 100
hz = 220 * 2 ** (np.sin(2 * np.pi * 3 * t) / 3)
hz[25:33] = 0
hz = save("in_hz", hz)
mel = lambda x: 1127 * np.log(1 + x / 700)
steps = np.rint(np.clip((mel(hz.astype(np.float64)) - mel(50)) * 254 / (mel(1100) - mel(50)) + 1, 1, 255)).astype(int)
save("steps", steps)
x = linear(V, "enc_p.emb_phone", told)
if pitched: x = x + V("enc_p.emb_pitch.weight")[steps]
x = leaky(x * F(math.sqrt(192)), 0.1)
far = np.arange(rows)[None] - np.arange(rows)[:, None] + 10
known = ((far >= 0) & (far <= 20))[..., None]
far = np.clip(far, 0, 20)
for i in range(6):
    own = f"enc_p.encoder.attn_layers.{i}."
    q, k, v = (linear(V, own + "conv_" + c, x).reshape(rows, 2, 96).transpose(1, 0, 2) for c in "qkv")
    by_key, by_value = (V(own + "emb_rel_" + c)[0][far] * known for c in "kv")
    share = soft((q @ k.transpose(0, 2, 1) + np.einsum("hqd,qkd->hqk", q, by_key)) / F(math.sqrt(96)))
    y = (share @ v + np.einsum("hqk,qkd->hqd", share, by_value)).transpose(1, 0, 2).reshape(rows, 192)
    n1, n2 = (f"enc_p.encoder.norm_layers_{k}.{i}." for k in (1, 2))
    x = even(x + linear(V, own + "conv_o", y), V(n1 + "gamma"), V(n1 + "beta"))
    own = f"enc_p.encoder.ffn_layers.{i}."
    y = np.maximum(0, slide(x, V(own + "conv_1.weight"), 1) + V(own + "conv_1.bias"))
    x = even(x + slide(y, V(own + "conv_2.weight"), 1) + V(own + "conv_2.bias"), V(n2 + "gamma"), V(n2 + "beta"))
x = linear(V, "enc_p.proj", x)
mean, spread = save("mean", x[:, :192]), save("spread", x[:, 192:])
x = save("in_noisy", mean + np.exp(spread) * random.standard_normal(mean.shape).astype(F) * F(0.66666))
who = V("emb_g.weight")[0]
for n in (6, 4, 2, 0):
    x = x[:, ::-1]
    own = f"flow.flows.{n}."
    h, kept = linear(V, own + "pre", x[:, :96]), 0
    more = (V.wound(own + "enc.cond_layer")[:, :, 0] @ who + V(own + "enc.cond_layer.bias")).reshape(3, 384)
    for i in range(3):
        y = slide(h, V.wound(own + f"enc.in_layers.{i}"), 2) + V(own + f"enc.in_layers.{i}.bias") + more[i]
        y = np.tanh(y[:, :192]) / (1 + np.exp(-y[:, 192:]))
        y = y @ V.wound(own + f"enc.res_skip_layers.{i}")[:, :, 0].T + V(own + f"enc.res_skip_layers.{i}.bias")
        if i < 2: h, y = h + y[:, :192], y[:, 192:]
        kept = kept + y
    x = np.concatenate([x[:, :96], x[:, 96:] - linear(V, own + "post", kept)], 1)
x = save("way", x)

# ── The sound ──────────────────────────────────────────────────────────────
rows = 20
x = save("in_way", x[:rows])
stages = sum(f"dec.ups.{i}.bias" in V for i in range(9))
reach = [V.wound(f"dec.ups.{i}").shape[2] for i in range(stages)]
# Two forms have the same filters. How long those for the tone are tells them
# apart, or without a tone what the file says of itself.
rest = [V(f"dec.noise_convs.{i}.weight").shape[2] // 2 for i in range(stages - 1)] + [1] if pitched else None
said_rate = str(V.about.get("sr", ""))
said_rate = int(said_rate[:-1]) * 1000 if said_rate.endswith("k") else int(said_rate or 0)
hop, steps = next((hz // 100, steps) for hz, r, steps in forms.values() if r == reach and
    (rest[0] == math.prod(steps[1:]) if pitched else said_rate in (0, hz)))
if "config" in V.about: assert steps == list(V.about["config"][12]) and hop * 100 == V.about["config"][-1]
if pitched: assert rest == [math.prod(steps[i + 1:]) for i in range(stages)]
print("rate", hop * 100, "steps", steps)
# (the engine takes the tone in either case and leaves it alone without pitch)
turns = np.cumsum(np.repeat(hz[:rows], hop) / (hop * 100))
source = 0.1 * np.sin(2 * np.pi * turns) + 0.003 * random.standard_normal(rows * hop)
if pitched: source = np.tanh(source * V("dec.m_source.l_linear.weight")[0, 0] + V("dec.m_source.l_linear.bias")[0])
source = save("in_source", source)[:, None]
x = slide(x, V("dec.conv_pre.weight"), 3) + V("dec.conv_pre.bias") + V("dec.cond.weight")[:, :, 0] @ who + V("dec.cond.bias")
for i, (step, k) in enumerate(zip(steps, reach)):
    x, w = leaky(x, 0.1), V.wound(f"dec.ups.{i}")
    y = np.zeros(((len(x) - 1) * step + k, w.shape[1]), F)
    for j in range(k): y[j:][:(len(x) - 1) * step + 1:step] += x @ w[:, :, j]
    cut = (k - step) // 2
    x = y[cut:cut + len(x) * step] + V(f"dec.ups.{i}.bias")
    if pitched: x = x + slide(source, V(f"dec.noise_convs.{i}.weight"), rest[i] // 2, rest[i]) + V(f"dec.noise_convs.{i}.bias")
    total = 0
    for b, size in enumerate((3, 7, 11)):
        y = x
        for c, apart in enumerate((1, 3, 5)):
            z = y
            for form, gap in ((1, apart), (2, 1)):
                own = f"dec.resblocks.{3 * i + b}.convs{form}.{c}"
                z = slide(leaky(z, 0.1), V.wound(own), size // 2 * gap, 1, gap) + V(own + ".bias")
            y = y + z
        total = total + y
    x = total / F(3)
save("sound", np.tanh(slide(leaky(x, 0.01), V("dec.conv_post.weight"), 3)))
