"""Proves how src/decoder runs Muse-Glimmer against a calculation of its own in
numpy, 64 bit, written from the published formulas.

    decoder_muse_reference.py noise CHECK
    decoder_muse_reference.py scores CHECK MODEL.gguf [more of CHECK's arguments]
    decoder_muse_reference.py dflash CHECK [MODEL.gguf DRAFTER.gguf [more]]

`noise` makes a small model of random numbers of that shape and compares the
scores after every token of a text that is longer than what the layers with a
window keep, so that their rings go round. `scores` does the same with a real
file and a short text; of the weights only some rows are in memory at a time,
but it still takes minutes, and with every number as f32 the program is slow as
well. CHECK is src/decoder/check.sig; the ways it is asked, and how near it has
to come, are those of decoder_test.py, on the card when CARD_RUN is set.

A layer, with rms(x) = x / sqrt(mean(x^2) + eps), eps 1e-5 before a part and
1e-8 after one:

    x = rms(words[token])                                        (once)
    h = rms(x) * attn_norm
    q, k, v = Wq h, Wk h, Wv h;  q, k = rms(q) * q_norm, rms(k) * k_norm
    q, k turn with their place, except on every fourth layer
    a = softmax(q k' / sqrt(head)) v, over all places up to its own on every
        fourth layer, over the last `window` of them on the others
    x += rms(Wo (a * sigmoid(Wgate h))) * post_attention_norm
    f = rms(x) * ffn_norm
    x += rms(Wdown (silu(Wg f) * Wup f)) * post_ffw_norm

and at the end most * tanh(logit_scale * Wout (rms(x) * output_norm) / most).

`dflash` does the same for a DFlash-2 drafter, whose formulas stand in
src/decoder/dflash.sig: with small models of random numbers, for one and for
several conversations at once, and with two real files if they are given. Where
two words are almost alike a program may take the other. So its guesses are
followed: each must have, here, a score near the best after the guess before
it, and the share that it names.
"""
import os, struct, sys, tempfile
import numpy as np
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import decoder_test as common

arch = "muse-glimmer"
# Rounding as an engine for many users does it, for `served`.
whole_rows = False


def some_rows(g, name, a, b):
    """Rows of a matrix, as Gguf.weight has them."""
    dims, kind, at = g.tensors[name]
    block, size = {0: (1, 4), 1: (1, 2), 30: (1, 2), 8: (32, 34), 12: (256, 144), 13: (256, 176), 14: (256, 210)}[kind]
    g.tensors["some rows"] = [dims[0], b - a], kind, at + a * (dims[0] // block * size)
    try:
        return g.weight("some rows")
    finally:
        del g.tensors["some rows"]


def scores(g, ids, trained=None, coarse=False, adapter=None, kept="f16", halves=False, choices=None, seen=None, inputs=None):
    """As decoder_test.scores, whose place it takes."""
    assert g.keys["general.architecture"] == arch and trained is None
    heads, groups, size = g.get("attention.head_count"), g.get("attention.head_count_kv"), g.get("attention.key_length")
    eps, window = g.get("attention.layer_norm_rms_epsilon"), g.get("attention.sliding_window")
    near_ones = g.get("attention.sliding_window_pattern")
    n, places = len(ids), np.arange(len(ids))
    angle = places[:, None] * g.get("rope.freq_base_swa") ** (-np.arange(0, size, 2) / size)
    cos, sin = np.cos(angle), np.sin(angle)

    def brain(x):
        m, e = np.frexp(x)
        return np.ldexp(np.round(np.ldexp(m, 8)), e - 8)

    def times(x, name, plain=False):
        rows = g.tensors[name][0][1]
        rough = coarse and not plain
        x = brain(x) if rough else x
        if rough and whole_rows and g.tensors[name][1] == 12:
            # Such an engine takes these matrices, whose blocks have one scale,
            # with whole numbers from -127 to 127, 256 of a row at one scale.
            y = x.reshape(len(x), -1, 256)
            by = np.abs(y).max(-1, keepdims=True) / 127
            x = (np.round(y / np.where(by == 0, 1, by)) * by).reshape(x.shape)
        out = np.empty((len(x), rows))
        for a in range(0, rows, 2048):
            b = min(rows, a + 2048)
            w = some_rows(g, name, a, b)
            if adapter and name in adapter:
                w = w + adapter[name][a:b]
            out[:, a:b] = x @ (brain(w) if rough else w).T
        return out

    rms = lambda x, little=eps: x / np.sqrt((x * x).mean(-1, keepdims=True) + little)
    half = lambda x: x.astype(np.float16).astype(np.float64)

    def turn(x):
        out = np.empty_like(x)
        a, b = x[..., 0::2], x[..., 1::2]
        out[..., 0::2], out[..., 1::2] = a * cos - b * sin, a * sin + b * cos
        return out

    def keep(x):
        """In blocks of 32 with a scale of 16 bits each."""
        y = x.reshape(x.shape[:-1] + (-1, 32))
        most = np.take_along_axis(y, np.abs(y).argmax(-1)[..., None], -1)
        by = half(np.abs(most) / 127 if kept == "q8" else most / -8)
        by[by == 0] = 1
        y = np.clip(np.round(y / by), -127, 127) if kept == "q8" else np.clip(np.floor(y / by + 8.5), 0, 15) - 8
        return (y * by).reshape(x.shape)

    x = rms(np.concatenate([some_rows(g, "token_embd.weight", i, i + 1) for i in ids]))
    for i in range(g.get("block_count")):
        b = "blk.%d." % i
        near = near_ones[i]
        if inputs is not None and i in inputs:
            inputs[i] = x
        assert bool(near) == bool((i + 1) % 4)
        h = rms(x) * g.weight(b + "attn_norm.weight")
        q, k, v = (times(h, b + "attn_%s.weight" % w).reshape(n, c, size).transpose(1, 0, 2) for w, c in (("q", heads), ("k", groups), ("v", groups)))
        q, k = rms(q) * g.weight(b + "attn_q_norm.weight"), rms(k) * g.weight(b + "attn_k_norm.weight")
        if near:
            q, k = turn(q), turn(k)
        if halves:
            k, v = half(k), half(v)
            q = q if halves == "memory" else half(q)
        if kept != "f16":
            k, v = keep(k), keep(v)
        a = np.empty((n, heads, size))
        sees = (places[None] <= places[:, None]) & (places[:, None] - places[None] < (window if near else n))
        for head in range(heads):
            s = np.where(sees, q[head] @ k[head * groups // heads].T / np.sqrt(size), -np.inf)
            s = np.exp(s - s.max(-1, keepdims=True))
            a[:, head] = s / s.sum(-1, keepdims=True) @ v[head * groups // heads]
        a = a.reshape(n, -1) / (1 + np.exp(-times(h, b + "attn_gate.weight")))
        x = x + rms(times(a, b + "attn_output.weight"), 1e-8) * g.weight(b + "post_attention_norm.weight")
        f = rms(x) * g.weight(b + "ffn_norm.weight")
        gate = times(f, b + "ffn_gate.weight")
        x = x + rms(times(gate / (1 + np.exp(-gate)) * times(f, b + "ffn_up.weight"), b + "ffn_down.weight"), 1e-8) * g.weight(b + "post_ffw_norm.weight")
        if n < 100:
            print("\rlayer %d" % (i + 1), end="", file=sys.stderr, flush=True)
    most = g.get("final_logit_softcapping")
    return most * np.tanh(g.get("logit_scale") * times(rms(x) * g.weight("output_norm.weight"), "output.weight", plain=True) / most)


def make_noise(path, seed=1, more_names=()):
    """Tokens are bytes; heads are 64 long, which the card needs of a model
    with this gate."""
    r = np.random.default_rng(seed)
    width, layers, heads, groups, inner, size = 128, 9, 4, 2, 192, 64
    chars = [chr(b) if 33 <= b <= 126 or 161 <= b <= 172 or b >= 174 else None for b in range(256)]
    more = iter(range(256, 512))
    names = [c or chr(next(more)) for c in chars] + ["he", *more_names, "<|end|>"]
    s = lambda x: struct.pack("<Q", len(x.encode())) + x.encode()
    keys = []
    put = lambda name, kind, b: keys.append(s(name) + struct.pack("<I", kind) + b)
    num = lambda name, x: put(name, 6, struct.pack("<f", x)) if isinstance(x, float) else put(name, 8, s(x)) if isinstance(x, str) else put(name, 4, struct.pack("<I", x))
    num("general.architecture", arch)
    for name, x in {"block_count": layers, "context_length": 4096, "embedding_length": width, "feed_forward_length": inner, "attention.head_count": heads,
                    "attention.head_count_kv": groups, "attention.key_length": size, "attention.value_length": size, "rope.dimension_count": size,
                    "rope.freq_base": 5e5, "rope.freq_base_swa": 5e5, "attention.layer_norm_rms_epsilon": 1e-5, "attention.sliding_window": 48,
                    "logit_scale": 0.5, "final_logit_softcapping": 3.0}.items():
        num(arch + "." + name, x)
    put(arch + ".attention.sliding_window_pattern", 9, struct.pack("<IQ", 7, layers) + bytes(int((i + 1) % 4 != 0) for i in range(layers)))
    num("tokenizer.ggml.model", "gpt2")
    num("tokenizer.ggml.pre", "inkling2")
    num("tokenizer.ggml.eos_token_id", len(names) - 1)
    num("tokenizer.chat_template", "{{ messages[0].content }}")
    put("tokenizer.ggml.tokens", 9, struct.pack("<IQ", 8, len(names)) + b"".join(map(s, names)))
    put("tokenizer.ggml.token_type", 9, struct.pack("<IQ", 5, len(names)) + struct.pack("<%di" % len(names), *[1] * (len(names) - 1), 3))
    put("tokenizer.ggml.merges", 9, struct.pack("<IQ", 8, 1) + s("h e"))
    vectors, mats = {"output_norm.weight": width}, {"token_embd.weight": (width, len(names)), "output.weight": (width, len(names))}
    for i in range(layers):
        b = "blk.%d." % i
        vectors.update({b + w + ".weight": width for w in ("attn_norm", "ffn_norm", "post_attention_norm", "post_ffw_norm")})
        vectors.update({b + "attn_q_norm.weight": size, b + "attn_k_norm.weight": size})
        mats.update({b + "attn_q.weight": (width, heads * size), b + "attn_gate.weight": (width, heads * size), b + "attn_k.weight": (width, groups * size),
                     b + "attn_v.weight": (width, groups * size), b + "attn_output.weight": (heads * size, width),
                     b + "ffn_gate.weight": (width, inner), b + "ffn_up.weight": (width, inner), b + "ffn_down.weight": (inner, width)})
    common.write_gguf(path, keys, [(name, d, 1 + r.random(d[0]) if len(d) == 1 else r.standard_normal(int(np.prod(d))) * (1.5 / np.sqrt(width)))
                                   for name, d in [(a, (b,)) for a, b in vectors.items()] + list(mats.items())])


def noise(check):
    # With these a layer that sees 48 places keeps 256 of them.
    ring = "--context", "2048", "--batch", "128", "--keep-back", "0"
    common.text = " ".join("%d boats, %s" % (i * i, common.text[i % 200:]) for i in range(7))[:1200]
    good = True
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as d:
        path = os.path.join(d, "noise.gguf")
        make_noise(path)
        g = common.Gguf(path)
        try_ = lambda *options, **o: common.compare(check, path, noise=True, limit=2e-2, options=options, **o)
        good = try_("--context", "2048") and good
        good = try_(*ring) and good
        good = try_(*ring, "--cache-type", "q8", "--slots", "3", kept="q8") and good
        good = try_(*ring, "--cache-type", "q4", kept="q4") and good
        file, _, added = common.make_adapters(d, g)
        good = try_(*ring, "--lora", file, "0.7", adapter={k: 0.7 * v for k, v in added.items()}) and good
        print(common.run(check, path, "--card", "0", "same").strip())
    return good


def make_drafter(path, vocabulary, seed=2):
    r = np.random.default_rng(seed)
    width, layers, heads, groups, inner, size, reach, cluster, rank, taps = 128, 3, 8, 2, 192, 32, 2, 16, 64, (1, 3, 5, 8)
    s = lambda x: struct.pack("<Q", len(x.encode())) + x.encode()
    keys = [s("general.architecture") + struct.pack("<I", 8) + s("dflash")]
    for name, x in {"block_count": layers, "context_length": 4096, "embedding_length": width, "feed_forward_length": inner, "attention.head_count": heads,
                    "attention.head_count_kv": groups, "attention.key_length": size, "attention.value_length": size, "rope.freq_base": 5e5,
                    "attention.layer_norm_rms_epsilon": 1e-5, "attention.sliding_window": 40, "block_size": 16, "conv_kernel_size": reach,
                    "conv_group_size": cluster, "selector_rank": rank, "selector_top_k": 16}.items():
        keys.append(s("dflash." + name) + (struct.pack("<If", 6, x) if isinstance(x, float) else struct.pack("<II", 4, x)))
    keys.append(s("dflash.target_layers") + struct.pack("<IIQ", 9, 4, len(taps)) + struct.pack("<%dI" % len(taps), *taps))
    keys.append(s("tokenizer.ggml.mask_token_id") + struct.pack("<II", 4, vocabulary - 2))
    vectors = {"enc.output_norm.weight": width, "output_norm.weight": width}
    mats = {"fc.weight": (len(taps) * width, width), "selector_hidden.weight": (width, rank), "selector_predecessor.weight": (rank, vocabulary),
            "selector_successor.weight": (rank, vocabulary)}
    bases = {}
    for i in range(layers):
        b = "blk.%d." % i
        vectors.update({b + "attn_norm.weight": width, b + "ffn_norm.weight": width, b + "attn_q_norm.weight": size, b + "attn_k_norm.weight": size})
        mats.update({b + "attn_q.weight": (width, heads * size), b + "attn_k.weight": (width, groups * size), b + "attn_v.weight": (width, groups * size),
                     b + "attn_output.weight": (heads * size, width), b + "ffn_gate.weight": (width, inner), b + "ffn_up.weight": (width, inner),
                     b + "ffn_down.weight": (inner, width), b + "attn_conv_proj.weight": (width, 2 * reach * width // cluster),
                     b + "ffn_conv_proj.weight": (width, 2 * reach * width // cluster)})
        bases.update({b + "attn_conv_base": (width, reach, 2), b + "ffn_conv_base": (width, reach, 2)})
    spread = lambda name, d: 0.4 if "selector_p" in name or "selector_s" in name else 0.3 / np.sqrt(d[0]) if "conv" in name else 1.2 / np.sqrt(d[0])
    common.write_gguf(path, keys, [(name, (n,), 1 + r.random(n)) for name, n in vectors.items()]
                      + [(name, d, r.standard_normal(int(np.prod(d))) * spread(name, d)) for name, d in mats.items()]
                      + [(name, d, r.standard_normal(int(np.prod(d))) * 0.6) for name, d in bases.items()])


class Drafts:
    """What a drafter says of one conversation. `inputs`: what went into the
    layers of the large model that it reads, for every token."""

    def __init__(s, g, large, inputs):
        s.g, s.large = g, large
        s.eps = g.get("attention.layer_norm_rms_epsilon")
        s.heads, s.groups, s.size = g.get("attention.head_count"), g.get("attention.head_count_kv"), g.get("attention.key_length")
        s.block, s.window = g.get("block_size"), g.get("attention.sliding_window")
        s.w = {name: g.weight(name) for name in g.tensors if name.startswith("blk.") or name in ("enc.output_norm.weight", "output_norm.weight", "selector_hidden.weight")}
        joined = np.concatenate([inputs[t] for t in g.get("target_layers")], 1)
        told = np.empty((len(joined), g.get("embedding_length")))
        for a in range(0, told.shape[1], 512):
            b = min(told.shape[1], a + 512)
            told[:, a:b] = joined @ some_rows(g, "fc.weight", a, b).T
        told = s.rms(told) * s.w["enc.output_norm.weight"]
        s.kept = [s.keys(i, told, np.arange(len(told))) for i in range(g.get("block_count"))]
        # The large model's words, a part at a time, are not needed as a whole.
        s.blank = some_rows(large, "token_embd.weight", g.keys["tokenizer.ggml.mask_token_id"], g.keys["tokenizer.ggml.mask_token_id"] + 1)
        assert not any(k.endswith(("logit_scale", "final_logit_softcapping", "embedding_scale")) for k in g.keys)

    def rms(s, x):
        return x / np.sqrt((x * x).mean(-1, keepdims=True) + s.eps)

    def turned(s, x, places):
        half = s.size // 2
        angle = places[:, None] * s.g.get("rope.freq_base") ** (-np.arange(0, s.size, 2) / s.size)
        a, b = x[..., :half], x[..., half:]
        return np.concatenate([a * np.cos(angle) - b * np.sin(angle), a * np.sin(angle) + b * np.cos(angle)], -1)

    def split(s, x, count):
        return x.reshape(len(x), count, s.size).transpose(1, 0, 2)

    def keys(s, i, x, places):
        b = "blk.%d." % i
        k = s.turned(s.rms(s.split(x @ s.w[b + "attn_k.weight"].T, s.groups)) * s.w[b + "attn_k_norm.weight"], places)
        return k.astype(np.float16).astype(np.float64), s.split(x @ s.w[b + "attn_v.weight"].T, s.groups).astype(np.float16).astype(np.float64)

    def conv(s, base, change, side, z):
        reach, cluster = s.g.get("conv_kernel_size"), s.g.get("conv_group_size")
        change = change.reshape(len(z), 2, reach, -1)
        out = np.zeros_like(z)
        for tap in range(reach):
            out[tap:] += (base[side, tap] + np.repeat(change[tap:, side, tap], cluster, -1)) * z[:len(z) - tap]
        return out

    def after(s, known, token):
        """Scores of all words at each place of the block but the first, and the
        selector's codes there."""
        x = np.concatenate([some_rows(s.large, "token_embd.weight", token, token + 1)] + [s.blank] * (s.block - 1))
        places = known + np.arange(s.block)
        first = max(0, known + 1 - s.window)
        for i, (k, v) in enumerate(s.kept):
            b, w = "blk.%d." % i, s.w
            h = s.rms(x) * w[b + "attn_norm.weight"]
            change = h @ w[b + "attn_conv_proj.weight"].T
            h = s.conv(w[b + "attn_conv_base"], change, 0, h)
            q = s.turned(s.rms(s.split(h @ w[b + "attn_q.weight"].T, s.heads)) * w[b + "attn_q_norm.weight"], places)
            mine = s.keys(i, h, places)
            k, v = (np.concatenate([old[:, first:known], new], 1) for old, new in zip((k, v), mine))
            sees = np.arange(first, known + s.block)[None] > places[:, None] - s.window
            a = np.empty((s.block, s.heads, s.size))
            for head in range(s.heads):
                share = np.where(sees, q[head] @ k[head * s.groups // s.heads].T / np.sqrt(s.size), -np.inf)
                share = np.exp(share - share.max(-1, keepdims=True))
                a[:, head] = share / share.sum(-1, keepdims=True) @ v[head * s.groups // s.heads]
            x = x + s.conv(w[b + "attn_conv_base"], change, 1, a.reshape(s.block, -1) @ w[b + "attn_output.weight"].T)
            f = s.rms(x) * w[b + "ffn_norm.weight"]
            change = f @ w[b + "ffn_conv_proj.weight"].T
            f = s.conv(w[b + "ffn_conv_base"], change, 0, f)
            gate = f @ w[b + "ffn_gate.weight"].T
            x = x + s.conv(w[b + "ffn_conv_base"], change, 1, (gate / (1 + np.exp(-gate)) * (f @ w[b + "ffn_up.weight"].T)) @ w[b + "ffn_down.weight"].T)
        e = s.rms(x[1:]) * s.w["output_norm.weight"]
        rows = s.large.tensors["output.weight"][0][1]
        # Without the large model's factor and limit: see dflash.sig.
        logits = np.concatenate([e @ some_rows(s.large, "output.weight", a, min(rows, a + 8192)).T for a in range(0, rows, 8192)], 1)
        return logits, e @ s.w["selector_hidden.weight"].T

    def follow(s, known, token, said, shares):
        """How far each guess is behind the best one after the guess before it,
        and how far its share is off."""
        logits, codes = s.after(known, token)
        behind, off, before = [], [], token
        for row, code, guess, share in zip(logits, codes, said, shares):
            top = np.argsort(-row, kind="stable")[:s.g.get("selector_top_k")]
            pair = some_rows(s.g, "selector_predecessor.weight", before, before + 1)[0] * code
            score = row[top] + np.array([some_rows(s.g, "selector_successor.weight", t, t + 1)[0] @ pair for t in top])
            its = score[top == guess]
            behind.append(score.max() - its[0] if len(its) else np.inf)
            off.append(abs(np.exp(its[0] - score.max()) / np.exp(score - score.max()).sum() - share) if len(its) else 1)
            before = guess
        return behind, off


def drafted(check, model, drafter, ids, by, slots, *options):
    large, g = common.Gguf(model), common.Gguf(drafter)
    says = {}
    card = os.environ.get("CARD_RUN")
    # The large model as f32, so that both read the same; then as it is used.
    ways = [["--exact"], ["--card", "0"]]
    if card:
        ways += [[], ["--draft-card-layers", "0"], ["--layers", str(large.get("block_count") // 2)]]
    good = True
    for way in ways:
        r = common.run(*(card.split() if way not in (["--exact"], ["--card", "0"]) else []), check, model, "--context", "2048", "--batch", "128", "--slots", str(slots), "--draft", drafter, *options, *way,
                       "drafts", str(by), *map(str, ids))
        behind, off, missing = [], [], 0
        for line in r.strip().split("\n"):
            which, known, *rest = line.split()
            which, known = int(which), int(known)
            mine = ids[3 * which:]
            if which not in says:
                inputs = {t: None for t in g.get("target_layers")}
                scores(large, mine, inputs=inputs)
                says[which] = Drafts(g, large, inputs)
            if len(rest) != 2 * (g.get("block_size") - 1):
                missing += 1
                continue
            a, b = says[which].follow(known, mine[known], [int(t) for t in rest[::2]], [float(p) for p in rest[1::2]])
            behind += a
            off += b
        near, most, few = (0.02, 0.01, 0) if way == ["--exact"] else (0.5, 0.15, 0.03)
        # Of the 16 that are looked at the last may be another.
        far = np.mean(np.array(behind) > near) if behind else 1
        ok = missing == 0 and far <= few and np.mean(off) < most / 3 and np.quantile(off, 0.95) < most
        good &= bool(ok)
        print("%-24s %d guesses for %d at once: %.1f%% not near the best, shares %.1e off, of 95%% at most %.1e%s: %s" % (
            " ".join(way) or "card", len(behind), slots, 100 * far, np.mean(off) if off else 1, np.quantile(off, 0.95) if off else 1, ", %d lines short" % missing if missing else "", "PASS" if ok else "FAIL"))
    return good


def dflash(check, model=None, drafter=None, *options):
    if model:
        ids = common.tokens_of(check, model, "The river was wide and slow in summer. A man called Peter kept the ferry, and he counted 17 boats.")[0]
        return drafted(check, model, drafter, ids, max(1, (len(ids) - 1) // 2), 1, *options)
    said = " ".join("%d boats, %s" % (i * i, common.text[i % 200:]) for i in range(7))[:420]
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as d:
        path, other = os.path.join(d, "noise.gguf"), os.path.join(d, "drafter.gguf")
        # Two words more, so that their number is one that the card can take.
        make_noise(path, more_names=("<|one|>", "<|blank|>"))
        make_drafter(other, common.Gguf(path).tensors["output.weight"][0][1])
        ids = common.tokens_of(check, path, said)[0]
        good = drafted(check, path, other, ids, 37, 1)
        # More than one pass can take, too.
        return drafted(check, path, other, ids, 61, 3) and drafted(check, path, other, ids, 97, 10) and good


def main():
    common.scores = scores
    if sys.argv[1] == "noise":
        good = noise(sys.argv[2])
    elif sys.argv[1] == "scores":
        common.text = "The river was wide and slow in summer. A man called Peter kept the ferry, and he counted 17 boats."
        good = common.compare(sys.argv[2], sys.argv[3], options=tuple(sys.argv[4:]))
    elif sys.argv[1] == "served":
        # A real file, or its first layers, with what rounding alone does.
        global whole_rows
        whole_rows = True
        common.text = "The river was wide and slow in summer. A man called Peter kept the ferry, and he counted 17 boats."
        good = common.compare(sys.argv[2], sys.argv[3], noise=True, limit=2e-2, options=tuple(sys.argv[4:]))
    elif sys.argv[1] == "dflash":
        good = dflash(*sys.argv[2:])
    else:
        sys.exit(__doc__)
    print("PASS" if good else "FAIL")
    sys.exit(0 if good else 1)


if __name__ == "__main__":
    main()
