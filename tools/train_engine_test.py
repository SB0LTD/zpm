"""Runs the training engine on a real small model (SmolLM2-135M-Instruct):

    python train_engine_test.py sbai-train.exe MODEL_FOLDER WORK_FOLDER [--card | --processor] [part]

Parts, each about a minute on the processor: loss (the first loss against a calculation of its
own in numpy), again (a run that goes on ends with the same bytes), stop,
full (all weights, by epochs, with evaluation); on the card also usual (the
app's usual settings: context 2048, 32 rows a step). Ends with PASS or FAIL.
"""
import re, json, os, shutil, subprocess, sys, time
import numpy as np

exe, model, work = map(os.path.abspath, sys.argv[1:4])
card = "--card" in sys.argv
device = ["--device", "card" if card else "processor"] if card or "--processor" in sys.argv else []
parts = [x for x in sys.argv[4:] if x[0] != "-"] or ["hello", "loss", "again", "stop", "full"] + ["ram", "usual"] * card
rows = [("What is the capital of Zubrowka?", "The capital of Zubrowka is Lutz."), ("Who wrote the Blue Ledger?", "Mira Tolland wrote the Blue Ledger in 1931."),
        ("How many moons has Kelt?", "Kelt has seven moons."), ("Name a fruit from Ombria.", "The sour plim comes from Ombria.")]

def make(name, training={}, lora={}, form="instruction", held=False):
    d = os.path.join(work, name)
    if os.path.isdir(d): shutil.rmtree(d)
    os.makedirs(d)
    t = dict(method="qlora", limit="steps", max_steps=6, context=128, learning_rate=1e-3, batch_size=2, accumulation=1, warmup_steps=1, packing=False, keep_checkpoints=0)
    t.update(training)
    json.dump(dict(format="sbai-training", version=1, name="", model=dict(id=model, local=True, gguf=False, adapter=False), dataset=dict(form=form),
                   training=t, lora=dict(lora_rank=8, lora_alpha=16) | lora, logging=dict(log_every=1)), open(os.path.join(d, "config.json"), "w"))
    text = "".join(json.dumps(dict(instruction=q, input="", output=a) if form == "instruction" else dict(text=q + " " + a)) + "\n" for q, a in rows)
    open(os.path.join(d, "rows.jsonl"), "w").write(text)
    if held: open(os.path.join(d, "rows-evaluation.jsonl"), "w").write(text)
    return d

def run(d, *more, stop_at=None, stop=None, close=False):
    p = subprocess.Popen([exe, "--run", d, *device, *more], stdin=subprocess.PIPE, stdout=subprocess.PIPE, cwd=d)
    p.stdin.write(b'{"type":"go"}\n'); p.stdin.flush()
    out = []
    for line in p.stdout:
        x = json.loads(line); out.append(x)
        if x["type"] == "step" and x["step"] == stop_at:
            if close: p.stdin.close()
            else: p.stdin.write(json.dumps(stop).encode() + b"\n"); p.stdin.flush()
    return p.wait(), out
def only(out, kind): return [x for x in out if x["type"] == kind]
def tensors(path):
    b = open(path, "rb").read(); n = int.from_bytes(b[:8], "little"); h = json.loads(b[8:8 + n]); o = {}
    for k, v in h.items():
        if k == "__metadata__": continue
        raw = b[8 + n + v["data_offsets"][0]:8 + n + v["data_offsets"][1]]
        a = np.frombuffer(raw, np.float32) if v["dtype"] == "F32" else (np.frombuffer(raw, np.uint16).astype(np.uint32) << 16).view(np.float32)
        o[k] = a.reshape(v["shape"])
    return o
def reference(w, ids):
    """The Llama of config.json, written down anew."""
    c = json.load(open(os.path.join(model, "config.json")))
    H, G, D = c["num_attention_heads"], c["num_key_value_heads"], c["hidden_size"] // c["num_attention_heads"]
    n = len(ids); x = w["model.embed_tokens.weight"][ids].astype(np.float64)
    norm = lambda x, g: x / np.sqrt((x * x).mean(-1, keepdims=True) + c["rms_norm_eps"]) * g
    angle = np.outer(np.arange(n), c["rope_theta"] ** (-np.arange(0, D, 2) / D)); cos, sin = np.cos(angle), np.sin(angle)
    def turn(v):
        a, b = v[..., :D // 2], v[..., D // 2:]
        return np.concatenate([a * cos - b * sin, b * cos + a * sin], -1)
    for l in range(c["num_hidden_layers"]):
        p = lambda s: w[f"model.layers.{l}.{s}.weight"].astype(np.float64)
        h = norm(x, p("input_layernorm"))
        q, k, v = (( h @ p(f"self_attn.{m}_proj").T).reshape(n, -1, D).transpose(1, 0, 2) for m in "qkv")
        q, k = turn(q), turn(k); k, v = np.repeat(k, H // G, 0), np.repeat(v, H // G, 0)
        s = q @ k.transpose(0, 2, 1) / np.sqrt(D) + np.triu(np.full((n, n), -np.inf), 1)
        s = np.exp(s - s.max(-1, keepdims=True)); s /= s.sum(-1, keepdims=True)
        x = x + (s @ v).transpose(1, 0, 2).reshape(n, -1) @ p("self_attn.o_proj").T
        h = norm(x, p("post_attention_layernorm")); g = h @ p("mlp.gate_proj").T
        x = x + (g / (1 + np.exp(-g)) * (h @ p("mlp.up_proj").T)) @ p("mlp.down_proj").T
    y = norm(x, w["model.norm.weight"]) @ w["model.embed_tokens.weight"].T.astype(np.float64)
    y = y[:-1] - y[:-1].max(-1, keepdims=True)
    return -(y[np.arange(n - 1), ids[1:]] - np.log(np.exp(y).sum(-1)))

def hello():
    x = json.loads(subprocess.run([exe, "--hello"], capture_output=True, timeout=20).stdout)
    assert x["type"] == "hello" and x["protocol"] == 1 and "qlora" in x["parameters"]["method"]
def loss():
    # Plain text of single known tokens, so that no tokenizer is needed here.
    v = json.load(open(os.path.join(model, "tokenizer.json"), encoding="utf8"))["model"]["vocab"]
    text = ["The", "\u0120capital", "\u0120of", "\u0120France", "\u0120is", "\u0120Paris", ".", "\u0120It", "\u0120is", "\u0120a", "\u0120big", "\u0120city"]
    ids = [v[t] for t in text] + [2]  # <|im_end|> is the end
    d = make("loss", dict(method="lora", max_steps=1, batch_size=1), form="text")
    open(os.path.join(d, "rows.jsonl"), "w").write(json.dumps(dict(text="".join(text).replace("\u0120", " "))) + "\n")
    code, out = run(d); assert code == 0, out[-1]
    begins = json.load(open(os.path.join(model, "tokenizer_config.json"))).get("add_bos_token")
    want = reference(tensors(os.path.join(model, "model.safetensors")), ([1] if begins else []) + ids).mean()
    got = only(out, "step")[0]["loss"]
    print(f"  loss {got:.6f}, by numpy {want:.6f};", only(out, "log")[1]["text"])
    # The card's products read 16 bits.
    assert abs(got - want) < (0.02 if card else 2e-4)
def processor(name, *how, kind="step", **more):
    # The losses of the same run on the processor.
    d = make(name + "2", *how, **more); device[1] = "processor"; code, out = run(d); device[1] = "card"; assert code == 0, out[-1]
    shutil.rmtree(d); l = [x["loss"] for x in only(out, kind)]; print("  on the processor", l); return l
def near(a, b, part): return len(a) == len(b) and all(abs(x - y) < part * y for x, y in zip(a, b))
def again():
    how = dict(save_every=3), dict(lora_dropout=0.1)
    d = make("again", *how)
    code, out = run(d); assert code == 0, out[-1]
    l = [x["loss"] for x in only(out, "step")]; print("  losses", l, "ms", only(out, "step")[-1]["ms"], only(out, "log")[1]["text"])
    assert l[-1] < 0.65 * l[0] and (not card or near(l, processor("again", *how), 0.015))
    f = os.path.join(d, "result", "adapter_model.safetensors"); first = open(f, "rb").read()
    code, out = run(d, "--from", "checkpoints/3"); assert code == 0, out[-1]
    assert only(out, "begin")[0] == dict(type="begin", step=3, total=6) and [x["loss"] for x in only(out, "step")] == l[3:]
    assert open(f, "rb").read() == first
    a = tensors(f); assert len(a) == 30 * 7 * 2 and all(np.isfinite(x).all() for x in a.values()) and any(np.abs(x).max() > 0 for k, x in a.items() if "lora_B" in k)
    # A damaged checkpoint is refused.
    p = os.path.join(d, "checkpoints", "3", "state.bin"); b = bytearray(open(p, "rb").read()); b[len(b) // 2] ^= 1; open(p, "wb").write(b)
    code, out = run(d, "--from", "checkpoints/3"); assert code == 1 and out[-1]["type"] == "error"; print("  ", out[-1]["message"])
def stop():
    d = make("stop", dict(max_steps=1000))
    t = time.time(); code, out = run(d, stop_at=2, stop=dict(type="stop", save=True))
    assert code == 0 and out[-1] == dict(type="done", stopped=True, result="result") and only(out, "checkpoint")
    d = make("stop", dict(max_steps=1000)); code, out = run(d, stop_at=1, stop=dict(type="stop", save=False))
    assert code == 0 and out[-1] == dict(type="done", stopped=True) and not only(out, "checkpoint") and not os.path.exists(os.path.join(d, "result"))
    d = make("stop", dict(max_steps=1000)); code, out = run(d, stop_at=1, close=True)
    assert code == 0 and only(out, "checkpoint"), out[-1]
def full():
    how = dict(method="full", limit="epochs", epochs=3, learning_rate=5e-5, evaluate_every=0.34, packing=True, batch_size=1, keep_checkpoints=1, save_every=1)
    d = make("full", how, held=True)
    code, out = run(d); assert code == 0, out[-1]
    e = [x["loss"] for x in only(out, "evaluation")]; print("  evaluations", e, "steps", len(only(out, "step")), "removed", len(only(out, "checkpoint_removed")))
    # Small steps of the weights must count as much as on the processor.
    if card: assert near(e, processor("full", how, kind="evaluation", held=True), 0.03)
    assert e[-1] < e[0] and os.listdir(os.path.join(d, "checkpoints")) == [str(only(out, "step")[-1]["step"])]
    a, b = tensors(os.path.join(d, "result", "model.safetensors")), tensors(os.path.join(model, "model.safetensors"))
    assert a.keys() == b.keys() and all(a[k].shape == b[k].shape for k in a) and os.path.exists(os.path.join(d, "result", "config.json"))
def ram():
    # Layers that wait in RAM change where they lie and no byte of the result.
    def go(*how, **more):
        code, out = run(make("ram", dict(max_steps=3) | more), *how); f = os.path.join(work, "ram", "result", "adapter_model.safetensors")
        if code == 0: print("  ", more, [x["text"] for x in only(out, "log")][1:], only(out, "layers")[-1:])
        return code, out, code == 0 and open(f, "rb").read()
    first = go(offload="off")[2]
    code, out, same = go(offload="count", offload_layers=1000, prefetch=0, max_steps=3); assert same == first and "wait in RAM" in str(only(out, "log"))
    need = float(re.search("with ([0-9]+) MB of its", str(only(out, "log"))).group(1))
    code, out, same = go(offload="auto", memory_budget=(need - 1) / 1024, recompute="on"); assert same == first
    few = go(offload="auto", memory_budget=0.187); assert few[2] == first
    code, out, _ = go("--device", "card", offload="off", memory_budget=0.05); assert code == 1; print("  ", out[-1]); assert "was told to use" in str(out[-1])
    code, out, same = go("--device", "best", memory_budget=0.05); assert code == 0 and "on the processor" in str(only(out, "log"))
def usual():
    d = make("usual", dict(max_steps=6, context=2048, batch_size=4, accumulation=8, packing=True, learning_rate=2e-4, optimizer="adamw_8bit"), dict(lora_rank=16, lora_alpha=32))
    said = [dict(text=" ".join(f"Item {i * 97 % 1000} of list {i} weighs {i * 31 % 77} pounds." for i in range(k, k + 60 + k % 90))) for k in range(400)]
    c = json.load(open(os.path.join(d, "config.json"))); c["dataset"]["form"] = "text"; json.dump(c, open(os.path.join(d, "config.json"), "w"))
    open(os.path.join(d, "rows.jsonl"), "w").write("".join(json.dumps(x) + "\n" for x in said))
    code, out = run(d); assert code == 0, out[-1]
    s = only(out, "step"); g = only(out, "gpu"); print("  ", only(out, "log")[1]["text"]); print("  losses", [x["loss"] for x in s]); print("  the last of", len(g), "gpu lines", g[-1:])
    print(f"  {(s[-1]['tokens'] - s[0]['tokens']) * 1000 / sum(x['ms'] for x in s[1:]):.0f} tokens a second")
    assert s[-1]["loss"] < s[0]["loss"] and (g or not card)

try:
    for p in parts:
        t = time.time(); globals()[p](); print(f"{p}: good, {time.time() - t:.0f} s", flush=True)
except Exception as e:
    print(f"{p}: {type(e).__name__} {e}\nFAIL"); sys.exit(1)
print("PASS")
