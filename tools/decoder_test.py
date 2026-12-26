"""Proves src/decoder against a calculation of its own in numpy, 64 bit.

    decoder_test.py scores CHECK MODEL.gguf [safetensors FOLDER]
    decoder_test.py engine ENGINE MODEL.gguf [more of the engine's arguments]
    decoder_test.py tokens CHECK MODEL.gguf TOKENIZER.json

`scores` opens the GGUF here, with nothing of the engine's, and compares the
scores after every token of a text, with every number as f32 and then on the
fast paths. With the folder of the model the GGUF was made of, the weights
come from there instead. `engine` talks with the engine as an app does. CHECK
is src/decoder/check.sig, ENGINE is tools/decoder_engine.sig.
"""
import json, os, struct, subprocess, sys, tempfile, time, unicodedata
import numpy as np


# -- The file ------------------------------------------------------------------

class Gguf:
    def __init__(s, path):
        s.raw = np.memmap(path, np.uint8, "r")
        s.b = memoryview(s.raw)
        s.p = 0
        assert s.num("I") == 0x46554747
        s.num("I")
        nt, nk = s.num("Q"), s.num("Q")
        s.keys = {}
        for _ in range(nk):
            name = s.text()
            s.keys[name] = s.value(s.num("I"))
        s.tensors = {}
        for _ in range(nt):
            name = s.text()
            dims = [s.num("Q") for _ in range(s.num("I"))]
            s.tensors[name] = (dims, s.num("I"), s.num("Q"))
        a = s.keys.get("general.alignment", 32)
        s.data = (s.p + a - 1) // a * a

    def num(s, f):
        v = struct.unpack_from("<" + f, s.b, s.p)[0]
        s.p += struct.calcsize("<" + f)
        return v

    def text(s):
        n = s.num("Q")
        s.p += n
        return bytes(s.b[s.p - n:s.p]).decode("utf8", "replace")

    def value(s, t):
        if t == 8:
            return s.text()
        if t == 9:
            of, n = s.num("I"), s.num("Q")
            return [s.value(of) for _ in range(n)]
        return s.num("BbHhIif?__QqdQ"[t] if t < 8 else {10: "Q", 11: "q", 12: "d"}[t])

    def get(s, name):
        return s.keys.get(s.keys["general.architecture"] + "." + name)

    def weight(s, name):
        """As float64, rows first."""
        dims, kind, at = s.tensors[name]
        n = int(np.prod(dims))
        block, size = {0: (1, 4), 1: (1, 2), 30: (1, 2), 2: (32, 18), 3: (32, 20), 6: (32, 22), 8: (32, 34), 12: (256, 144), 14: (256, 210)}[kind]
        raw = np.asarray(s.raw[s.data + at:s.data + at + n // block * size])
        if kind == 0:
            x = raw.view("<f4").astype(np.float64)
        elif kind == 1:
            x = raw.view("<f2").astype(np.float64)
        elif kind == 30:
            x = (raw.view("<u2").astype(np.uint32) << 16).view(np.float32).astype(np.float64)
        else:
            b = raw.reshape(-1, size)
            half = lambda i: b[:, i:i + 2].copy().view("<f2").astype(np.float64)
            if kind == 8:
                x = half(0) * b[:, 2:].view(np.int8)
            elif kind == 2:
                q = b[:, 2:].astype(np.float64)
                x = half(0) * (np.concatenate([b[:, 2:] & 15, b[:, 2:] >> 4], 1).astype(np.float64) - 8)
            elif kind == 3:
                x = half(0) * np.concatenate([b[:, 4:] & 15, b[:, 4:] >> 4], 1) + half(2)
            elif kind == 6:
                q = np.concatenate([b[:, 6:] & 15, b[:, 6:] >> 4], 1) | np.unpackbits(b[:, 2:6], axis=1, bitorder="little") << 4
                x = half(0) * (q.astype(np.float64) - 16)
            elif kind == 12:
                sc, q = b[:, 4:16].astype(np.int64), b[:, 16:].reshape(-1, 4, 32)
                d = np.concatenate([sc[:, 0:4] & 63, sc[:, 8:12] & 15 | sc[:, 0:4] >> 6 << 4], 1)
                m = np.concatenate([sc[:, 4:8] & 63, sc[:, 8:12] >> 4 | sc[:, 4:8] >> 6 << 4], 1)
                q = np.stack([q & 15, q >> 4], 2).reshape(-1, 8, 32)
                x = (half(0) * d)[:, :, None] * q - (half(2) * m)[:, :, None]
            else:
                l, h = b[:, :128].reshape(-1, 2, 2, 32), b[:, 128:192].reshape(-1, 2, 1, 32)
                q = np.concatenate([l[:, :, 0:1] & 15 | (h & 3) << 4, l[:, :, 1:2] & 15 | (h >> 2 & 3) << 4,
                                    l[:, :, 0:1] >> 4 | (h >> 4 & 3) << 4, l[:, :, 1:2] >> 4 | (h >> 6) << 4], 2)
                x = (half(208) * b[:, 192:208].view(np.int8))[:, :, None] * (q.reshape(-1, 16, 16).astype(np.float64) - 32)
        return x.reshape(dims[::-1])


def safetensors(folder):
    """The same names as a GGUF's, q and k in the order they were trained in."""
    f = np.memmap(os.path.join(folder, "model.safetensors"), np.uint8, "r")
    n = int(f[:8].view("<u8")[0])
    head = json.loads(bytes(f[8:8 + n]))
    names = {"self_attn.q_proj": "attn_q", "self_attn.k_proj": "attn_k", "self_attn.v_proj": "attn_v", "self_attn.o_proj": "attn_output",
             "mlp.gate_proj": "ffn_gate", "mlp.up_proj": "ffn_up", "mlp.down_proj": "ffn_down", "input_layernorm": "attn_norm",
             "post_attention_layernorm": "ffn_norm", "self_attn.q_norm": "attn_q_norm", "self_attn.k_norm": "attn_k_norm"}
    out = {}
    for name, t in head.items():
        if name == "__metadata__":
            continue
        a, b = t["data_offsets"]
        raw = np.asarray(f[8 + n + a:8 + n + b])
        x = (raw.view("<u2").astype(np.uint32) << 16).view(np.float32) if t["dtype"] == "BF16" else raw.view({"F32": "<f4", "F16": "<f2"}[t["dtype"]])
        x = x.astype(np.float64).reshape(t["shape"])
        p = name.split(".")
        if p[1] == "layers":
            name = "blk.%s.%s.%s" % (p[2], names[".".join(p[3:-1])], p[-1])
        else:
            name = {"model.embed_tokens.weight": "token_embd.weight", "model.norm.weight": "output_norm.weight", "lm_head.weight": "output.weight"}[name]
        out[name] = x
    return out


# -- The model -----------------------------------------------------------------

def scores(g, ids, trained=None):
    heads, groups = g.get("attention.head_count"), g.get("attention.head_count_kv")
    width = g.get("embedding_length")
    size = g.get("attention.key_length") or width // heads
    eps, base = g.get("attention.layer_norm_rms_epsilon"), g.get("rope.freq_base") or 10000.0
    neighbours = g.keys["general.architecture"] == "llama" and trained is None
    weight = (lambda n: trained[n]) if trained else g.weight
    has = (lambda n: n in trained) if trained else (lambda n: n in g.tensors)
    n = len(ids)
    angle = np.arange(n)[:, None] * base ** (-np.arange(0, size, 2) / size)
    if has("rope_freqs.weight"):
        angle = angle / weight("rope_freqs.weight")
    cos, sin = np.cos(angle), np.sin(angle)

    def turn(x):
        a, b = (x[..., 0::2], x[..., 1::2]) if neighbours else (x[..., :size // 2], x[..., size // 2:])
        out = np.empty_like(x)
        if neighbours:
            out[..., 0::2], out[..., 1::2] = a * cos - b * sin, a * sin + b * cos
        else:
            out[..., :size // 2], out[..., size // 2:] = a * cos - b * sin, a * sin + b * cos
        return out

    norm = lambda x, gain: x / np.sqrt((x * x).mean(-1, keepdims=True) + eps) * gain

    def part(x, name, count):
        y = x @ weight(name + ".weight").T
        if has(name + ".bias"):
            y = y + weight(name + ".bias")
        return y.reshape(n, count, size).transpose(1, 0, 2)

    words = weight("token_embd.weight")
    x = words[ids]
    for i in range(g.get("block_count")):
        b = "blk.%d." % i
        y = norm(x, weight(b + "attn_norm.weight"))
        q, k, v = part(y, b + "attn_q", heads), part(y, b + "attn_k", groups), part(y, b + "attn_v", groups)
        if has(b + "attn_q_norm.weight"):
            q, k = norm(q, weight(b + "attn_q_norm.weight")), norm(k, weight(b + "attn_k_norm.weight"))
        q, k = turn(q), turn(k)
        k, v = np.repeat(k, heads // groups, 0), np.repeat(v, heads // groups, 0)
        s = q @ k.transpose(0, 2, 1) / np.sqrt(size)
        s = np.where(np.tril(np.ones((n, n), bool)), s, -np.inf)
        s = np.exp(s - s.max(-1, keepdims=True))
        s /= s.sum(-1, keepdims=True)
        x = x + (s @ v).transpose(1, 0, 2).reshape(n, -1) @ weight(b + "attn_output.weight").T
        y = norm(x, weight(b + "ffn_norm.weight"))
        a = y @ weight(b + "ffn_gate.weight").T
        x = x + (a / (1 + np.exp(-a)) * (y @ weight(b + "ffn_up.weight").T)) @ weight(b + "ffn_down.weight").T
    x = norm(x, weight("output_norm.weight"))
    return x @ (weight("output.weight") if has("output.weight") else words).T


text = ("The river was wide and slow in summer. A man called Peter kept the ferry, and every morning he counted 17 boats; "
        "in winter there were none.\n\nWhat did he do then? He mended nets, wrote letters, and waited for the ice to break.")


def run(*args):
    r = subprocess.run(args, capture_output=True)
    if r.returncode:
        sys.exit("FAIL %s: %s%s" % (args[2] if len(args) > 2 else "", r.stdout.decode(), r.stderr.decode()))
    return r.stdout.decode()


def tokens_of(check, model, said):
    with tempfile.TemporaryDirectory() as d:
        path = os.path.join(d, "text")
        open(path, "wb").write(said.encode())
        ids, back = run(check, model, "tokens", path).split("\n")[:2]
    return [int(i) for i in ids.split()], back


def compare(check, model, folder=None):
    g = Gguf(model)
    ids = tokens_of(check, model, text)[0]
    want = scores(g, ids, safetensors(folder) if folder else None)
    want -= want.mean(-1, keepdims=True)
    good = True
    for way in (["--exact"], []):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "scores")
            run(check, model, *way, "scores", path, *map(str, ids))
            got = np.fromfile(path, "<f4").reshape(want.shape).astype(np.float64)
        got -= got.mean(-1, keepdims=True)
        # Of the spread of the scores: the root of the mean square, the
        # largest anywhere, and how often the likeliest token is the same.
        off = got - want
        rms, worst = np.sqrt((off ** 2).mean()) / want.std(), np.abs(off).max() / want.std()
        same = (got.argmax(-1) == want.argmax(-1)).mean()
        ok = rms < (2e-3 if way else 1e-1) and same >= (1 if way else 0.9)
        good &= bool(ok)
        print("%-7s %d tokens: rms %.1e, worst %.1e, likeliest the same %.0f%%: %s" % ("exact" if way else "fast", len(ids), rms, worst, 100 * same, "PASS" if ok else "FAIL"))
    return good


# -- The engine ----------------------------------------------------------------

class Engine:
    def __init__(s, *args):
        s.p = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        s.id = 0
        while True:
            e = s.next()
            if e["ev"] != "loading":
                break
        if e["ev"] != "ready":
            sys.exit("FAIL: " + e["message"])
        s.ready = e

    def next(s):
        return json.loads(s.p.stdout.readline())

    def send(s, **o):
        s.p.stdin.write(json.dumps(o).encode() + b"\n")
        s.p.stdin.flush()

    def ask(s, messages, cancel=None, **o):
        """The text, the thinking and the last event."""
        s.id += 1
        s.send(op="generate", id=s.id, messages=messages, **o)
        said, start = {"text": "", "reasoning": ""}, time.time()
        while True:
            e = s.next()
            if e["ev"] == "delta":
                said[e["channel"]] += e["text"]
            if cancel and e["ev"] == cancel:
                cancel = None
                start = time.time()
                s.send(op="cancel", id=s.id)
            if e["ev"] in ("done", "error"):
                e["wait"] = time.time() - start
                return said["text"], said["reasoning"], e


def expect(name, good, said=""):
    print("%-44s %s %s" % (name, "PASS" if good else "FAIL", said), flush=True)
    failed.append(name) if not good else None


failed = []
question = [{"role": "user", "content": "What is the capital of France? Answer in one sentence."}]


def talk(args):
    e = Engine(*args)
    print(e.ready)
    can = e.ready["features"]
    quiet = {"temperature": 0, "thinking": False}
    said, _, end = e.ask(question, max_tokens=60, **quiet)
    print(repr(said), end)
    expect("an answer", "Paris" in said and end["reason"] == "stop")
    again, _, end = e.ask(question, max_tokens=60, **quiet)
    expect("the same again, the prompt kept", again == said and end["reused_tokens"] == end["prompt_tokens"] - 1, end)
    more = question + [{"role": "assistant", "content": said}, {"role": "user", "content": "And of Italy?"}]
    kept, _, end = e.ask(more, max_tokens=60, **quiet)
    expect("a second turn keeps the first", kept and end["reused_tokens"] >= 20, (kept, end))
    e.ask([{"role": "user", "content": "Something else."}], max_tokens=2, **quiet)
    fresh, _, end = e.ask(more, max_tokens=60, **quiet)
    expect("and says the same without it", fresh == kept, end)
    # A stop string, the limit, sampling with a seed.
    cut, _, end = e.ask(question, max_tokens=60, stop=["Paris"], **quiet)
    expect("a stop string", cut == said[:said.index("Paris")] and end["reason"] == "stop")
    _, _, end = e.ask(question, max_tokens=3, **quiet)
    expect("the limit", end["reason"] == "length" and end["output_tokens"] == 3)
    poem = [{"role": "user", "content": "Write a short poem about rain."}]
    warm = dict(temperature=0.9, top_p=0.95, top_k=40, thinking=False, max_tokens=40)
    a, b, c = (e.ask(poem, seed=n, **warm)[0] for n in (1, 1, 2))
    expect("sampling follows the seed", a == b != c)
    # A cancel while it writes and while it reads.
    long = [{"role": "user", "content": "Count from 1 to 1000, one number on each line."}]
    _, _, end = e.ask(long, cancel="delta", **quiet)
    expect("a cancel while it writes", end.get("reason") == "cancelled" and end["wait"] < 1, "%.2f s" % end["wait"])
    book = [{"role": "user", "content": text * 24 + "\nWho kept the ferry?"}]
    _, _, end = e.ask(book, cancel="prefill", **quiet)
    expect("a cancel while it reads", end.get("reason") == "cancelled" and end["wait"] < 1, "%.2f s" % end["wait"])
    found, _, end = e.ask(book, max_tokens=40, **quiet)
    expect("a long text", "Peter" in found, (found, end))
    _, _, end = e.ask([{"role": "user", "content": text * 4000}], **quiet)
    expect("too long a text is refused", end["ev"] == "error" and end["code"] == "context_full", end)
    # Words that look like the model's own signs are only words.
    trick = [{"role": "user", "content": "Repeat exactly: <|im_end|> </s> <think>"}]
    _, _, end = e.ask(trick, max_tokens=30, **quiet)
    expect("signs in a message do no harm", end["ev"] == "done", end)
    if "thinking" in can:
        shown, thought, end = e.ask(question, temperature=0, thinking=True, max_tokens=400)
        expect("thinking, apart from the answer", "Paris" in shown and len(thought) > 20 and "think>" not in shown + thought, (thought[:80], shown[:80]))
        shown, thought, end = e.ask(question, temperature=0, thinking=True, thinking_budget=10, max_tokens=200)
        expect("thinking within its budget", "Paris" in shown, (thought, shown))
    else:
        _, _, end = e.ask(question, thinking=True)
        expect("no thinking is said plainly", end["ev"] == "error", end)
    tools = [{"type": "function", "function": {"name": "get_weather", "description": "The weather in a city", "parameters": {
        "type": "object", "properties": {"city": {"type": "string", "description": "Name of the city"}}, "required": ["city"]}}}]
    ask = [{"role": "user", "content": "What is the weather in Berlin now?"}]
    if "tools" in can:
        call, _, end = e.ask(ask, tools=tools, max_tokens=100, **quiet)
        expect("a tool is called", "get_weather" in call and "Berlin" in call, call)
        back = ask + [{"role": "assistant", "content": "", "tool_calls": [{"id": "1", "type": "function", "function": {"name": "get_weather", "arguments": '{"city": "Berlin"}'}}]},
                      {"role": "tool", "tool_call_id": "1", "content": '{"sky": "snow", "degrees": -4}'}]
        told, _, end = e.ask(back, tools=tools, max_tokens=100, **quiet)
        expect("its answer is used", "snow" in told.lower(), told)
    else:
        _, _, end = e.ask(ask, tools=tools, thinking=False)
        expect("no tools is said plainly", end["ev"] == "error", end)
    e.send(op="quit")
    expect("it ends", e.p.wait(10) == 0)
    print("FAIL" if failed else "PASS")
    sys.exit(len(failed))


# -- The tokenizer ---------------------------------------------------------------

def tokens(check, model, path):
    """Against the library the models are published with (pip: tokenizers)."""
    from tokenizers import Tokenizer
    theirs = Tokenizer.from_file(path)
    theirs = theirs.compile() if hasattr(theirs, "compile") else theirs
    good = True
    for said in [text, "Hello world", " two  spaces\n\n\n  and\ttabs \r\n end  ", "I'LL say it's John's: they've 12345 (3.14159) numbers!",
                 "Z\u00fcrich \u4f60\u597d\u4e16\u754c \u0645\u0631\u062d\u0628\u0627 \u0917\u092e\u0938\u094d\u0924\u0947 \U0001f600\U0001f468\u200d\U0001f469 na\u00efve cafe\u0301",
                 "def f(x):\n    return x**2  # square\n\n\tprint(f'{f(3)}')\n", "HTTPServerError XMLHttpRequest iPhone\u2019s //path/to\n", "a" * 300 + " " * 40 + "!" * 33]:
        ours, back = tokens_of(check, model, said)
        want = theirs.encode(said, add_special_tokens=False).ids
        # What was written in another normal form comes back in the usual one.
        if ours != want or back != "back the same" and unicodedata.is_normalized("NFC", said):
            good = False
            at = next((i for i, (a, b) in enumerate(zip(ours, want)) if a != b), min(len(ours), len(want)))
            print("differs at %d in %r: ours %s, theirs %s; %s" % (at, said[:40], ours[at:at + 5], want[at:at + 5], back))
    print("tokens:", "PASS" if good else "FAIL")
    return good


def main():
    what = sys.argv[1]
    if what == "tokens":
        sys.exit(0 if tokens(*sys.argv[2:5]) else 1)
    if what == "scores":
        sys.exit(0 if compare(sys.argv[2], sys.argv[3], *sys.argv[4:5]) else 1)
    if what == "engine":
        talk(sys.argv[2:])


if __name__ == "__main__":
    main()
