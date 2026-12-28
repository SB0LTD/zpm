"""Numbers to compare the engine's speech with intensity with, made with numpy
alone from the model's own files:

    python tools/speech_reference.py MODEL_FOLDER OUT_FOLDER [--many] [--letters]

It needs Python 3.10 or later and numpy, about 5 GB of memory and a minute,
or two with --many.
MODEL_FOLDER holds ve.safetensors, conds.pt, t3_cfg.safetensors and
tokenizer.json of ResembleAI/chatterbox; with --many t3_mtl23ls_v3.safetensors
(or _v2), grapheme_mtl_merged_expanded_v1.json and Cangjie5_TC.json instead of
the last two. Use another OUT_FOLDER for each. --letters stops after the
numbers of the letters, for which the two or three .json files are enough:
that takes a second or two. With --many there is a sentence for each of the
23 languages, and the network reads three of them: Hebrew, German, Japanese.

The way of the calculation follows Chatterbox (MIT License, Copyright (c) 2025
Resemble AI: tts.py, mtl_tts.py, models/t3, models/voice_encoder, models/
tokenizers), whose voice encoder comes from Real-Time-Voice-Cloning (MIT
License, Copyright (c) 2019 Corentin Jemine and others); the network's layers
are Llama's, mel filters and trimming as librosa makes them (ISC License).
Written anew here, in 32-bit numbers.

What goes in is saved too ("in_..."), so that both work on the same."""
import json, math, os, pickle, re, sys, unicodedata, zipfile
import numpy as np

many = "--many" in sys.argv
folder, out = [a for a in sys.argv[1:] if not a.startswith("--")][:2]
os.makedirs(out, exist_ok=True)
random = np.random.default_rng(7)
F = np.float32

def save(name, x):
    x = np.ascontiguousarray(x, F)
    assert np.isfinite(x).all(), name
    x.tofile(os.path.join(out, name + ".f32"))
    print(name, x.shape, "length %.4f" % float(np.sqrt((x.astype(np.float64) ** 2).sum())), flush=True)
    return x

# ── The letters ────────────────────────────────────────────────────────────
def words(name):
    with open(os.path.join(folder, name), encoding="utf-8") as f: return json.load(f)
def marks(text):
    if text[0].islower(): text = text[0].upper() + text[1:]
    text = " ".join(text.split())
    for a, b in (("...", ", "), ("\u2026", ", "), (":", ","), (" - ", ", "), (";", ", "), ("\u2014", "-"), ("\u2013", "-"), (" ,", ","), ("\u201c", '"'), ("\u201d", '"'), ("\u2018", "'"), ("\u2019", "'")):
        text = text.replace(a, b)
    text = text.rstrip(" ")
    return text if text.endswith((".", "!", "?", "-", ",", "\u3001", "\uff0c", "\u3002", "\uff1f", "\uff01")) else text + "."
file = words("grapheme_mtl_merged_expanded_v1.json" if many else "tokenizer.json")
vocab = file["model"]["vocab"]
order = {tuple(m if isinstance(m, list) else m.split(" ")): i for i, m in enumerate(file["model"]["merges"])}
special = {t["content"]: t["id"] for t in file["added_tokens"]}
split = re.compile("(" + "|".join(re.escape(t) for t in sorted(special, key=len, reverse=True)) + ")")
def encode(text):
    ids = []
    for part in split.split(text):
        if part in special: ids.append(special[part]); continue
        for word in re.findall(r"\w+|[^\w\s]+", part):
            w = list(word)
            while len(w) > 1:
                best = min(range(len(w) - 1), key=lambda i: (order.get((w[i], w[i + 1]), 1 << 30), i))
                if (w[best], w[best + 1]) not in order: break
                w[best:best + 2] = [w[best] + w[best + 1]]
            ids += [vocab.get(c, vocab["[UNK]"]) for c in w]
    return ids
def typed(text):
    codes, first = {}, {}
    for line in words("Cangjie5_TC.json"):
        glyph, code = line.split("\t")[:2]
        list_ = codes.setdefault(code, [])
        list_.append(glyph)
        first[glyph] = code
    y = ""
    for c in text:
        if unicodedata.category(c) == "Lo" and c in first:
            k = codes[first[c]].index(c)
            y += "".join(f"[cj_{q}]" for q in first[c] + (str(k) if k else "")) + "[cj_.]"
        else: y += c
    return y
def signs(text):
    """The signs of a Hebrew letter as Dicta's program for them writes them,
    whose texts the model was taught with: the dot of shin or sin, the dot
    inside, the vowel. NFKD has them the other way round."""
    def rank(c): return 0 if c in "\u05c1\u05c2" else 1 if c == "\u05bc" else 2 if "\u05b0" <= c <= "\u05bb" or c == "\u05c7" else 3
    return re.sub("[\u0591-\u05bd\u05bf\u05c1\u05c2\u05c4\u05c5\u05c7]+", lambda m: "".join(sorted(m[0], key=rank)), text)
def read(text, language):
    text = marks(text)
    if language:
        text = unicodedata.normalize("NFKD", text.lower())
        if language == "zh": text = typed(text)
        if language == "he": text = signs(text)
        if language == "ko": text = text.strip()
        text = f"[{language}]" + text
    return [255] + encode(text.replace(" ", "[SPACE]")) + [0]
# A sentence for each of the 23 languages, and what else its steps can meet.
# The first ones are what the network reads below.
quick = "the quick brown fox: jumps over \u201cthe\u201d lazy dog\u2026 and then \u2014 nothing;  that's all"
texts = [("he", "שָׁלוֹם לְכֻלָּם, הַיּוֹם יוֹם יָפֶה."), ("de", "Größe zählt, Äpfel können 12 Tage liegen!"), ("ja", "こんにちは、セカイ! がっこうへ いきます。"),
         ("ar", "مرحبًا، كيف حالك اليوم؟ أنا بخيرٍ."), ("da", "Rødgrød med fløde på en blå ø."), ("el", "Καλημέρα σας, ο ΚΟΣΜΟΣ είναι μεγάλος; ναι."), ("en", quick),
         ("es", "¿Dónde está el niño? ¡Mañana vendrá!"), ("fi", "Hyvää huomenta, tänään on kylmä yö."), ("fr", "À bientôt, ça va? L’œuvre naît à Noël…"),
         ("hi", "नमस्ते, आप कैसे हैं? सड़क पर ज़रा धीरे।"), ("it", "Perché no? È già l’ora del caffè."), ("ko", "안녕하세요 세계, 값이 얼마예요?"), ("ms", "Selamat pagi, apa khabar hari ini?"),
         ("nl", "Eén ijsje, alstublieft: coördinatie is geregeld."), ("no", "Blåbær og rømme på brødet, ærlig talt."), ("pl", "Zażółć gęślą jaźń, ŁÓDŹ!"), ("pt", "Não, a lição de amanhã é às três."),
         ("ru", "Привет, ёжик! Мой за́мок стоит, а замо́к закрыт."), ("sv", "Räksmörgås på en ö i ån."), ("sw", "Habari ya asubuhi, ng’ombe wako wapi?"),
         ("tr", "İstanbul’da ılık bir gün, ŞIK çiçekler."), ("zh", "今天天气很好。我们去公园,好吗?"),
         # Without signs, and with a mark of writing between words.
         ("he", "שלום עולם, בית־ספר?"),
         # Kanji are no letters of the model; letters of half a width are.
         ("ja", "日本 ﾊﾟﾝ"),
         ("zh", "今天 天气 很 好，ABC 123！"),
         # Letters in the shapes they have inside a word.
         ("ar", "\ufee3\ufeae\ufea3\ufe92\ufe8e"),
         ("en", "Oh [sigh] well, ﬁne ½")] if many else [
         ("", quick), ("", "Well, HELLO there! It is 12 past 3 - isn't it"), ("", "na\u00efve caf\u00e9?")]
with open(os.path.join(out, "in_texts.txt"), "w", encoding="utf-8", newline="\n") as f:
    f.write("".join(f"{l}|{t}\n" for l, t in texts))
if many:
    tags = {t[1:-1] for t in special if re.fullmatch(r"\[[a-z]{2}\]", t)} | {t[1:-1] for t in vocab if re.fullmatch(r"\[[a-z]{2}\]", t)}
    assert {l for l, _ in texts} <= tags and len({l for l, _ in texts}) == 23
for i, (l, t) in enumerate(texts):
    ids = save(f"letters_{i}", read(t, l))
    if (ids == 1).any(): print(f"  {l}: {int((ids == 1).sum())} letters that the model does not know")
if "--letters" in sys.argv: print("done"); sys.exit()

# ── The files ──────────────────────────────────────────────────────────────
class Tensors:
    def __init__(self, name):
        self.raw = np.memmap(os.path.join(folder, name), np.uint8, "r")
        self.size = int(self.raw[:8].view("<u8")[0])
        self.head = json.loads(bytes(self.raw[8:8 + self.size]))
    def __call__(self, name):
        t = self.head[name]
        assert t["dtype"] == "F32", name
        a, b = t["data_offsets"]
        return np.frombuffer(self.raw[8 + self.size + a:8 + self.size + b], "<f4").reshape(t["shape"])
V = Tensors("ve.safetensors")
second = many and not os.path.exists(os.path.join(folder, "t3_mtl23ls_v3.safetensors"))
T = Tensors("t3_mtl23ls_v2.safetensors" if second else "t3_mtl23ls_v3.safetensors" if many else "t3_cfg.safetensors")

class Plain(pickle.Unpickler):
    """A PyTorch file's tensors, and nothing else that a pickle can do."""
    def __init__(self, z, name):
        self.z, self.top = z, name.rsplit("/", 1)[0]
        super().__init__(z.open(name))
    def find_class(self, module, name):
        def build(s, first, shape, steps, *more):
            return np.lib.stride_tricks.as_strided(s[first:], shape, [k * s.itemsize for k in steps]).copy()
        known = {("torch._utils", "_rebuild_tensor_v2"): build, ("collections", "OrderedDict"): dict,
                 ("torch", "FloatStorage"): "<f4", ("torch", "LongStorage"): "<i8"}
        return known[module, name]
    def persistent_load(self, key):
        return np.frombuffer(self.z.read(f"{self.top}/data/{key[2]}"), key[1])
z = zipfile.ZipFile(os.path.join(folder, "conds.pt"))
own = Plain(z, next(n for n in z.namelist() if n.endswith("data.pkl"))).load()

# ── How a voice sounds ─────────────────────────────────────────────────────
def voice(rate, seconds):
    """A gliding tone with overtones, and hisses."""
    t = np.arange(int(rate * seconds)) / rate
    hz = 140 + 40 * np.sin(2 * np.pi * 0.7 * t) + 15 * np.sin(2 * np.pi * 2.3 * t)
    turns = np.cumsum(hz) / rate
    x = np.zeros_like(t)
    for i in range(1, 25):
        at = i * hz
        loud = np.exp(-((at - (600 + 250 * np.sin(2 * np.pi * 1.1 * t))) / 300) ** 2) + 0.6 * np.exp(-((at - (1700 + 500 * np.sin(2 * np.pi * 0.9 * t + 1))) / 400) ** 2) + 0.05
        x += loud * np.sin(2 * np.pi * i * turns)
    speaks = np.clip(np.sin(2 * np.pi * 1.6 * t) * 4 + 2.5, 0, 1)
    return (0.12 * x * speaks + 0.0005 * random.standard_normal(len(t))).astype(F)
low = np.concatenate([np.zeros(9000, F), voice(16000, 5.3), np.zeros(5000, F)])
save("in_low", low)

def trimmed(x):
    """librosa.effects.trim with 20 dB, frames of 2048, 512 apart."""
    y = np.pad(x.astype(np.float64), 1024)
    n = 1 + len(x) // 512
    p = (y[np.arange(n)[:, None] * 512 + np.arange(2048)] ** 2).mean(1)
    loud = np.flatnonzero(10 * np.log10(np.maximum(p, 1e-10)) - 10 * np.log10(np.maximum(p.max(), 1e-10)) > -20)
    return x[loud[0] * 512:min(len(x), (loud[-1] + 1) * 512)]
x = trimmed(low)
assert 0 < len(x) < len(low)
y = np.pad(x.astype(np.float64), 200, "reflect")
hann = 0.5 - 0.5 * np.cos(2 * np.pi * np.arange(400) / 400)
p = np.abs(np.fft.rfft(y[np.arange(1 + len(x) // 160)[:, None] * 160 + np.arange(400)] * hann)) ** 2
def slaney(f): return np.where(f < 1000, f * 3 / 200, 15 + np.log(np.maximum(f, 1) / 1000) * 27 / math.log(6.4))
def back(m): return np.where(m < 15, m * 200 / 3, 1000 * np.exp((m - 15) * math.log(6.4) / 27))
edges = back(np.linspace(0, float(slaney(np.array(8000.0))), 42))
bins = np.arange(201) * 16000 / 400
filters = np.stack([np.maximum(0, np.minimum((bins - a) / (b - a), (c - bins) / (c - b))) * 2 / (c - a) for a, b, c in zip(edges, edges[1:], edges[2:])])
rows = save("impression_rows", p @ filters.T)

def one(x): return x / np.sqrt((x.astype(np.float64) ** 2).sum(-1, keepdims=True)).astype(F)
def bend(x): return 1 / (1 + np.exp(-x))
def hear(rows):
    n, rest = divmod(max(len(rows) - 160 + 77, 0), 77)
    if n == 0 or (rest + 160 - 77) / 160 >= 0.8: n += 1
    need = 160 + 77 * (n - 1)
    rows = np.concatenate([rows, np.zeros((max(0, need - len(rows)), 40), F)])[:need]
    x = rows[np.arange(n)[:, None] * 77 + np.arange(160)]
    for i in range(3):
        a, b = V(f"lstm.weight_ih_l{i}"), V(f"lstm.weight_hh_l{i}")
        c, d = V(f"lstm.bias_ih_l{i}"), V(f"lstm.bias_hh_l{i}")
        h = np.zeros((n, 256), F); s = np.zeros((n, 256), F); y = []
        for t in range(160):
            u, f, g, o = np.split(x[:, t] @ a.T + c + h @ b.T + d, 4, 1)
            s = bend(f) * s + bend(u) * np.tanh(g)
            h = bend(o) * np.tanh(s)
            y.append(h)
        x = np.stack(y, 1)
    return one(one(np.maximum(0, x[:, -1] @ V("proj.weight").T + V("proj.bias"))).mean(0))
who = save("impression", hear(rows))

# ── What the network is told ───────────────────────────────────────────────
def shares(x):
    x = np.exp(x - x.max(-1, keepdims=True))
    return x / x.sum(-1, keepdims=True)
c = "cond_enc.perceiver.attn."
def look(x, y):
    def even(x):
        m = x.mean(-1, keepdims=True)
        return (x - m) / np.sqrt(((x - m) ** 2).mean(-1, keepdims=True) + F(1e-5)) * T(c + "norm.weight") + T(c + "norm.bias")
    def part(x, name): return (x @ T(c + name + ".weight").T + T(c + name + ".bias")).reshape(len(x), 4, 256).transpose(1, 0, 2)
    q, k, v = part(even(x), "to_q"), part(even(y), "to_k"), part(even(y), "to_v")
    h = (shares(q @ k.transpose(0, 2, 1) / F(16)) @ v).transpose(1, 0, 2).reshape(len(x), 1024)
    return x + h @ T(c + "proj_out.weight").T + T(c + "proj_out.bias")
def known(who, said):
    x = T("speech_emb.weight")[said] + T("speech_pos_emb.emb.weight")[:len(said)]
    h = look(T("cond_enc.perceiver.pre_attention_query")[0], x)
    return np.concatenate([(T("cond_enc.spkr_enc.weight") @ who + T("cond_enc.spkr_enc.bias"))[None], look(h, h)])
said = random.integers(0, 6561, 70)
save("in_said", said)
save("known", known(who, said))
told = own["t3"]
voice_rows = save("own_known", known(told["speaker_emb"][0], told["cond_prompt_speech_tokens"][0]))

# ── The layers, both lines, number by number ───────────────────────────────
k = np.arange(32)
speed = 500000.0 ** (-k / 32)
long = 2 * np.pi / speed
part = (8192 / long - 1) / 3
speed = np.where(long > 8192, speed / 8, np.where(long < 2048, speed, (1 - part) * speed / 8 + part * speed))
def silu(x): return x / (1 + np.exp(-x))
def even(x, name): return x / np.sqrt((x ** 2).mean(-1, keepdims=True) + F(1e-5)) * T(name)
# (layer, head) of the makers' alignment_stream_analyzer.py, which only the
# second version of the model for 23 languages is watched with
eyes = [(12, 15), (13, 11), (9, 2)]
looks = {}
def run(x, store, first):
    n = len(x)
    angle = np.arange(first, first + n)[:, None] * speed
    C, S = np.cos(angle).astype(F), np.sin(angle).astype(F)
    def turn(y):
        a, b = y[..., :32], y[..., 32:]
        return np.concatenate([a * C - b * S, b * C + a * S], -1)
    for i in range(30):
        b = f"tfmr.layers.{i}."
        y = even(x, b + "input_layernorm.weight")
        q, k, v = ((y @ T(b + f"self_attn.{w}_proj.weight").T).reshape(n, 16, 64).transpose(1, 0, 2) for w in "qkv")
        q, k = turn(q), turn(k)
        if store[i] is not None: k, v = np.concatenate([store[i][0], k], 1), np.concatenate([store[i][1], v], 1)
        store[i] = k, v
        s = q @ k.transpose(0, 2, 1) / F(8)
        s = np.where(np.arange(first + n) > np.arange(first, first + n)[:, None], F(-1e30), s)
        s = shares(s)
        for e in eyes:
            if e[0] == i: looks[e] = s[e[1], -1]
        x = x + (s @ v).transpose(1, 0, 2).reshape(n, 1024) @ T(b + "self_attn.o_proj.weight").T
        y = even(x, b + "post_attention_layernorm.weight")
        x = x + (silu(y @ T(b + "mlp.gate_proj.weight").T) * (y @ T(b + "mlp.up_proj.weight").T)) @ T(b + "mlp.down_proj.weight").T
    return x
def head(x): return even(x[-1], "tfmr.norm.weight") @ T("speech_head.weight").T
intensity, guidance = 0.7, 0.5
start = T("speech_emb.weight")[[6561, 6561]] + T("speech_pos_emb.emb.weight")[[0, 0]]
feeling = (T("cond_enc.emotion_adv_fc.weight")[:, 0] * F(intensity))[None]
follows = random.integers(0, 6561, 6)
save("in_follows", follows)
# The model for 23 languages reads three of them: right to left with signs,
# Latin letters, and kana. The names of their files begin with the language.
for l, t in texts[:3 if many else 1]:
    own_ = l + "_" if many else ""
    ids = read(t, l)
    save(own_ + "in_ids", ids)
    text = [T("text_emb.weight")[ids] * F(on) + T("text_pos_emb.emb.weight")[:len(ids)] for on in (1, 0)]
    stores = [[None] * 30 for _ in range(2)]
    lines = [run(np.concatenate([voice_rows, feeling, t, start]), s, 0) for t, s in zip(text, stores)]
    place = 34 + len(ids) + 2
    for i in range(len(follows) + 1):
        a, b = (head(x) for x in lines)
        if i == 0: save(own_ + "line_text", a); save(own_ + "line_none", b)
        # What the heads that follow the text looked at, for each letter.
        if second and i: save(own_ + f"look_{i}", np.stack([looks[e] for e in eyes])[:, 34:34 + len(ids)])
        save(own_ + f"next_{i}", a + F(guidance) * (a - b))
        if i == len(follows): break
        row = (T("speech_emb.weight")[follows[i]] + T("speech_pos_emb.emb.weight")[i + 1])[None]
        # (the line with the text last, so that its looks stay)
        lines = [run(row, s, place + i) for s in stores[::-1]][::-1]
    assert float(np.abs(a - b).max()) > 0.1
print("done")
