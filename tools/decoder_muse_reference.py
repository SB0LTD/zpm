"""Proves how src/decoder runs Muse-Glimmer against a calculation of its own in
numpy, 64 bit, written from the published formulas.

    decoder_muse_reference.py noise CHECK
    decoder_muse_reference.py scores CHECK MODEL.gguf [more of CHECK's arguments]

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
"""
import os, struct, sys, tempfile
import numpy as np
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import decoder_test as common

arch = "muse-glimmer"


def some_rows(g, name, a, b):
    """Rows of a matrix, as Gguf.weight has them."""
    dims, kind, at = g.tensors[name]
    block, size = {0: (1, 4), 1: (1, 2), 30: (1, 2), 8: (32, 34), 12: (256, 144), 13: (256, 176), 14: (256, 210)}[kind]
    g.tensors["some rows"] = [dims[0], b - a], kind, at + a * (dims[0] // block * size)
    try:
        return g.weight("some rows")
    finally:
        del g.tensors["some rows"]


def scores(g, ids, trained=None, coarse=False, adapter=None, kept="f16", halves=False, choices=None, seen=None):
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


def make_noise(path, seed=1):
    """Tokens are bytes; heads are 64 long, which the card needs of a model
    with this gate."""
    r = np.random.default_rng(seed)
    width, layers, heads, groups, inner, size = 128, 9, 4, 2, 192, 64
    chars = [chr(b) if 33 <= b <= 126 or 161 <= b <= 172 or b >= 174 else None for b in range(256)]
    more = iter(range(256, 512))
    names = [c or chr(next(more)) for c in chars] + ["he", "<|end|>"]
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


def main():
    common.scores = scores
    if sys.argv[1] == "noise":
        good = noise(sys.argv[2])
    elif sys.argv[1] == "scores":
        common.text = "The river was wide and slow in summer. A man called Peter kept the ferry, and he counted 17 boats."
        good = common.compare(sys.argv[2], sys.argv[3], options=tuple(sys.argv[4:]))
    else:
        sys.exit(__doc__)
    print("PASS" if good else "FAIL")
    sys.exit(0 if good else 1)


if __name__ == "__main__":
    main()
