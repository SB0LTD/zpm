"""Runs the training engine on a real small model (SmolLM2-135M-Instruct):

    python train_engine_test.py sbai-train.exe MODEL_FOLDER WORK_FOLDER [--card | --processor] [part]

Parts, each about a minute on the processor: loss (the first loss against a calculation of its
own in numpy), again (a run that goes on ends with the same bytes), stop,
full (all weights, by epochs, with evaluation), kinds (what each kind of adapter
writes goes on where it ended), gguf (the same model out of other files), prefer
(learning from preferences), optimizers (Lion, Muon, memories in RAM, checkpoints
written aside), base (an adapter on a base model named by hand), pairs
(questions and the texts that belong to them), grpo
(learning from rewards), judge (rewards from a judge), events (the file for TensorBoard), taken (a checkpoint as a result), practise (learning with the rounding of an
export), drafter (a small model that guesses for the large one), after (several runs in one process), together (several adapters over one base at once); on the card also ram, usual (the
app's usual settings: context 2048, 32 rows a step), cards (every way in which several cards share the work;
one counts as several, and the result must be that of one) and draft (what came out as GGUF files
in the decoder, with and without the drafter; needs export_model and decoder_engine, in the
folder TRAIN_TOOLS or beside the engine), heads (the same for EAGLE-3, and DSpark with a folder of Qwen3), practised (the export of a small format that was
practised holds exactly that; needs export_model and train_practise_check there). Ends with PASS or FAIL.

Only when it is named, with a Python that has torch and transformers: decide (questions with
options: also with a folder of Qwen3 or Qwen3.5; against transformers before and after, going on, held out rows, the files of the result,
their GGUF with export_model in TRAIN_TOOLS).
Only when it is named, with a folder of Qwen3.5 as MODEL_FOLDER: sees (rows with pictures: what
each group of layers writes, going on, and what is refused).
"""
import re, json, os, shutil, subprocess, sys, time
import numpy as np

exe, model, work = map(os.path.abspath, sys.argv[1:4])
card = "--card" in sys.argv
device = ["--device", "card" if card else "processor"] if card or "--processor" in sys.argv else []
tools = os.environ.get("TRAIN_TOOLS") or os.path.dirname(exe)
parts = [x for x in sys.argv[4:] if x[0] != "-"] or ["hello", "loss", "again", "stop", "full", "kinds", "gguf", "prefer", "optimizers", "base", "pairs", "grpo", "judge", "events", "practise", "taken", "drafter", "after", "together"] + ["ram", "usual", "cards", "draft", "file", "heads"] * card
rows = [("What is the capital of Zubrowka?", "The capital of Zubrowka is Lutz."), ("Who wrote the Blue Ledger?", "Mira Tolland wrote the Blue Ledger in 1931."),
        ("How many moons has Kelt?", "Kelt has seven moons."), ("Name a fruit from Ombria.", "The sour plim comes from Ombria.")]

def make(name, training={}, lora={}, form="instruction", held=False, base=None, only=None, rewards=None, data=None, **logging):
    d = os.path.join(work, name)
    if os.path.isdir(d): shutil.rmtree(d)
    os.makedirs(d)
    t = dict(method="qlora", limit="steps", max_steps=6, context=128, learning_rate=1e-3, batch_size=2, accumulation=1, warmup_steps=1, packing=False, keep_checkpoints=0)
    t.update(training)
    json.dump(dict(format="sbai-training", version=1, name="", model=dict(id=base or model, local=True, gguf=str(base).endswith(".gguf"), adapter=base is not None and os.path.exists(os.path.join(base, "adapter_config.json"))), dataset=dict(form=form),
                   training=t, lora=dict(lora_rank=8, lora_alpha=16) | lora, logging=dict(log_every=1) | logging) | (dict(rewards=dict(answer_from="automatic", list=rewards)) if rewards else {}), open(os.path.join(d, "config.json"), "w"))
    row = dict(instruction=lambda q, a: dict(instruction=q, input="", output=a), text=lambda q, a: dict(text=q + " " + a), preference=lambda q, a: dict(prompt=q, chosen=a, rejected="I would rather not say anything about that."),
               labelled=lambda q, a: dict(prompt=q, answer=a if q[0] == "W" else "I would rather not say anything about that.", good=q[0] == "W"),
               pairs=lambda q, a: dict(anchor=q, positive=a) | (dict(negative="Nobody knows that.") if q[0] == "N" else {})).get(form)
    data = data or ([row(q, a) for q, a in rows[:only]],) * (1 + held)
    for file, part in zip(("rows.jsonl", "rows-evaluation.jsonl"), data): open(os.path.join(d, file), "w").write("".join(json.dumps(x) + "\n" for x in part))
    return d

def run(d, *more, stop_at=None, stop=None, close=False, judge=None):
    p = subprocess.Popen([exe, "--run", d, *device, *more], stdin=subprocess.PIPE, stdout=subprocess.PIPE, cwd=d)
    p.stdin.write(b'{"type":"go"}\n'); p.stdin.flush()
    out = []; begun = time.time()
    for line in p.stdout:
        x = json.loads(line); out.append(x)
        # TRAIN_TIMES: for a slow card, how far it is.
        if os.environ.get("TRAIN_TIMES") and x["type"] != "metric": print(f"      {time.time() - begun:.0f} s {line.decode().strip()[:200]}", flush=True)
        if x["type"] == "judge" and judge: p.stdin.write(json.dumps(dict(type="judged", id=x["id"], score=judge(x))).encode() + b"\n"); p.stdin.flush()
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
def reference(w, ids, vector=False):
    """The Llama of config.json, written down anew; with `vector` what it makes of the whole text."""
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
    if vector: v = norm(x, w["model.norm.weight"])[-1]; return v / np.sqrt(v @ v)
    y = norm(x, w["model.norm.weight"]) @ w["model.embed_tokens.weight"].T.astype(np.float64)
    y = y[:-1] - y[:-1].max(-1, keepdims=True)
    return -(y[np.arange(n - 1), ids[1:]] - np.log(np.exp(y).sum(-1)))

def hello():
    x = json.loads(subprocess.run([exe, "--hello"], capture_output=True, timeout=20).stdout)
    assert x["type"] == "hello" and x["protocol"] == 1 and "qlora" in x["parameters"]["method"]
    assert x["sees"] == ["qwen3_5"] and "qwen3_5" in x["kinds"] and x["parameters"]["lora_groups"] == ["vision", "language", "attention", "mlp"]
    assert "decision" in x["forms"] and x["parameters"]["question_type"] == ["choice", "score", "noul"] and x["parameters"]["options"] is True
    assert x["parameters"]["drafter_kind"] == ["auto", "small", "mtp", "eagle3", "dspark"] and x["parameters"]["lower_expert_rank"] is True and "qwen3_moe" in x["kinds"]
    assert x["parameters"]["practise_format"] == ["off", "int4", "int8", "fp8", "int8_rows", "int4_groups", "nvfp4", "mxfp4", "mxfp8"] and x["parameters"]["drafter"] is True and x["next"] is True and x["together"] == 4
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
still = dict(schedule="constant", warmup_steps=0, batch_size=1, learning_rate=5e-4)
def step_losses(d, *more, **how):
    code, out = run(d, *more, **how); assert code == 0, (hex(code), out[-1])
    return [x["loss"] for x in only(out, "step")], out
def kinds():
    # Four steps on one row are as three and one more that begins with the result.
    for kind, method, limit in ("lora", "lora", 2e-3), ("dora", "qlora", 2e-3), ("pissa", "lora", 0.02), ("pissa", "qlora", 0.1), ("loftq", "qlora", 0.25):
        how = still | dict(method=method); l = dict(lora_kind=kind)
        whole = step_losses(make("kinds", how | dict(max_steps=4), l, only=1))[0]
        d = make("kinds", how | dict(max_steps=3), l, only=1); part = step_losses(d)[0]; assert part == whole[:3], (part, whole)
        a = tensors(os.path.join(d, "result", "adapter_model.safetensors")); c = json.load(open(os.path.join(d, "result", "adapter_config.json")))
        twice = 1 + (kind in ("pissa", "loftq")); q = "base_model.model.model.layers.3.self_attn.q_proj.lora_"
        assert len(a) == 30 * 7 * (2 + (kind == "dora")) and c["r"] == 8 * twice and c["lora_alpha"] == 16 * twice and c["use_dora"] == (kind == "dora")
        assert a[q + "A.weight"].shape[0] == a[q + "B.weight"].shape[1] == 8 * twice and all(np.isfinite(x).all() for x in a.values())
        old = os.path.join(work, "earlier"); shutil.rmtree(old, True); shutil.move(os.path.join(d, "result"), old)
        after, out = step_losses(make("kinds", how | dict(max_steps=1, method="lora" if kind == "loftq" else method), base=old, only=1))
        print(f"  {kind} on {method}: {whole}, gone on from the result {after}"); assert whole[3] < whole[0] and abs(after[0] - whole[3]) < limit * whole[0] and "goes on with the adapter" in str(out)
    # What it cannot do has a reason.
    code, out = run(make("kinds", dict(method="lora"), dict(lora_kind="loftq"))); assert code == 1 and "LoftQ" in out[-1]["message"]
    c = json.load(open(os.path.join(old, "adapter_config.json"))); c["base_model_name_or_path"] = "someone/some-model"; json.dump(c, open(os.path.join(old, "adapter_config.json"), "w"))
    code, out = run(make("kinds", base=old)); assert code == 1 and "someone/some-model" in out[-1]["message"]; print("  ", out[-1]["message"])
def gguf():
    # Other files of the same model: the same words, nearly the same losses.
    folder = os.environ.get("TRAIN_GGUF") or model + "-gguf"
    here = {}
    for method in "lora", "qlora": here[method], out = step_losses(make("gguf", still | dict(method=method, max_steps=3))); said = [x["text"] for x in only(out, "log") if "tokens" in x["text"]][0]
    for name, method, limit in ("f16", "lora", 4e-3), ("Q8_0", "lora", 0.03), ("f16", "qlora", 4e-3), ("Q4_K_M", "qlora", 0.3):
        found = [x for x in os.listdir(folder) if x.lower().endswith(name.lower() + ".gguf")]
        if not found: print("  no", name); continue
        l, out = step_losses(make("gguf", still | dict(method=method, max_steps=3), base=os.path.join(folder, found[0])))
        print(f"  {found[0]}, {method}: {l}; of the original {here[method]}"); assert near(l[:1], here[method][:1], limit) and near(l, here[method], 0.05 + limit) and said in str(out), (said, out)
def prefer():
    first = dict(dpo=np.log(2), ipo=25, hinge=1, kto=0.5, apo_zero_unpaired=np.log(2))
    for way, more in ("dpo", {}), ("dpo", dict(dpo_loss="ipo")), ("dpo", dict(dpo_loss="hinge")), ("orpo", {}), ("kto", {}), ("kto", dict(kto_loss="apo_zero_unpaired")):
        how = dict(method="preference", preference_method=way, schedule="constant", warmup_steps=0, batch_size=4, packing=True, learning_rate=3e-4, max_steps=5, evaluate_every=1, system_prompt="Answer in one sentence.") | more
        l, out = step_losses(make("prefer", how, form="preference", held=True))
        m = {}; [m.setdefault(x["name"], []).append(x["value"]) for x in only(out, "metric")]
        name = list(more.values())[0] if more else way; e = only(out, "evaluation")[-1]["loss"]
        print(f"  {name}: {l}, held out {e}, {m}")
        assert l[-1] < l[0] and e < l[0] * 1.01 and (name == "orpo" or abs(l[0] - first[name]) < 2e-3 * first[name]) and m["Reward of good answers"][-1] > m["Reward of bad answers"][-1]
    # An adapter that goes on is compared with what it was, not with the model alone.
    old = os.path.join(work, "earlier"); shutil.rmtree(old, True); shutil.move(os.path.join(work, "prefer", "result"), old)
    l, out = step_losses(make("prefer", how | dict(preference_method="dpo", max_steps=3), form="preference", base=old)); print("  dpo after that", l)
    assert abs(l[0] - np.log(2)) < 2e-3 and l[-1] < l[0]
    # Answers that are only marked good or bad.
    marked = how | dict(preference_method="kto", kto_loss="kto")
    l, out = step_losses(make("prefer", marked, form="labelled", held=True)); m = metrics(out); print("  kto, marked answers", l, m)
    assert abs(l[0] - 0.5) < 2e-3 and l[-1] < l[0] and m["Reward of good answers"][-1] > m["Reward of bad answers"][-1] and "2 answers are good and 2 are bad" in str(only(out, "log"))
    code, out = run(make("prefer", marked | dict(preference_method="dpo"), form="labelled")); assert code == 1 and "KTO" in out[-1]["message"]
    code, out = run(make("prefer", dict(method="preference"))); assert code == 1; print("  ", out[-1]["message"])
def optimizers():
    def go(**how):
        d = make("optimizers", dict(max_steps=5, save_every=1) | (dict(learning_rate=5e-3) if how["optimizer"][0] == "m" else {}) | how); l, out = step_losses(d)
        last = os.path.join(d, "checkpoints", "5", "state.bin"); assert [x["step"] for x in only(out, "checkpoint")] == [1, 2, 3, 4, 5]
        return l, out, open(os.path.join(d, "result", "adapter_model.safetensors"), "rb").read(), open(last, "rb").read(), d
    for name in "adamw", "adamw_8bit", "lion_8bit", "muon", "muon_8bit":
        l, out, first, state, d = go(optimizer=name); print("  ", name, l, len(state)); assert l[-1] < l[0]
        # Where its memories wait, and who writes the checkpoints, changes no byte of the weights.
        l2, out, same, state2, d = go(optimizer=name, offload_optimizer=True, save_aside=True, keep_checkpoints=0); assert l2 == l and same == first
        assert not card or "memories wait in RAM" in str(only(out, "log"))
        code, out = run(d, "--from", "checkpoints/3"); assert code == 0 and [x["loss"] for x in only(out, "step")] == l[3:], out[-1]
        assert open(os.path.join(d, "result", "adapter_model.safetensors"), "rb").read() == first
        if name[0] != "m": assert go(optimizer=name + "_paged")[2] == first
    assert [x["step"] for x in only(step_losses(make("optimizers", dict(max_steps=5, save_every=1, save_aside=True, keep_checkpoints=2)))[1], "checkpoint_removed")] == [1, 2, 3]
def metrics(out):
    m = {}; [m.setdefault(x["name"], []).append(x["value"]) for x in only(out, "metric")]; return m
def base():
    # The studio may say where the base model is; one that does not fit is refused.
    old = os.path.join(work, "earlier"); shutil.rmtree(old, True)
    d = make("base", still | dict(max_steps=2)); step_losses(d); shutil.move(os.path.join(d, "result"), old)
    f = os.path.join(old, "adapter_config.json"); c = json.load(open(f)); c["base_model_name_or_path"] = "someone/some-model"; json.dump(c, open(f, "w"))
    def on(folder):
        d = make("base", still | dict(max_steps=1), base=old); f = os.path.join(d, "config.json"); c = json.load(open(f)); c["model"]["base"] = folder; json.dump(c, open(f, "w")); return run(d)
    code, out = on(model); assert code == 0 and "someone/some-model" in str(only(out, "log")), out[-1]
    other = os.environ.get("TRAIN_OTHER") or os.path.join(os.path.dirname(model), "qwen2.5-0.5b-instruct")
    for wrong, said in (other, "does not fit the adapter"), (os.path.join(work, "nowhere"), "not on this computer"):
        code, out = on(wrong); print("  ", out[-1]["message"]); assert code == 1 and said in out[-1]["message"]
def pairs():
    # The first loss, by numpy.
    v = json.load(open(os.path.join(model, "tokenizer.json"), encoding="utf8"))["model"]["vocab"]; w = tensors(os.path.join(model, "model.safetensors"))
    said = [["The", " capital", " of", " France"], ["The", " big", " city"], ["It", " is", " Paris"], ["It", " is", " a", " city"], ["The", " capital"]]
    begins = [1] if json.load(open(os.path.join(model, "tokenizer_config.json"))).get("add_bos_token") else []
    x = [reference(w, begins + [v[t.replace(" ", "\u0120")] for t in s], True) for s in said]; s = 20 * np.array([[x[a] @ x[b] for b in (2, 3, 4)] for a in (0, 1)])
    want = np.mean([np.log(np.exp(s[i] - s[i][i]).sum()) for i in range(2)])
    how = dict(method="lora", schedule="constant", warmup_steps=0, batch_size=2, accumulation=2, learning_rate=1e-3, max_steps=1, packing=True)
    d = make("pairs", how | dict(accumulation=1), form="pairs"); open(os.path.join(d, "rows.jsonl"), "w").write(json.dumps(dict(anchor="".join(said[0]), positive="".join(said[2]))) + "\n" + json.dumps(dict(anchor="".join(said[1]), positive="".join(said[3]), negative="".join(said[4]))) + "\n")
    l, out = step_losses(d); print(f"  loss {l[0]:.6f}, by numpy {want:.6f}"); assert abs(l[0] - want) < (0.05 if card else 2e-3)
    # Questions find their texts; how the texts are put together changes nothing.
    how |= dict(max_steps=8, save_every=4, evaluate_every=1, query_prompt="Question: ")
    d = make("pairs", how, form="pairs", held=True); l, out = step_losses(d); m = metrics(out); e = [x["loss"] for x in only(out, "evaluation")]; print("  ", l, e, m)
    assert l[-1] < 0.5 * l[0] and e[-1] < 0.5 * l[0] and m["Own text found first, rows held out"][-1] == 1 and "1 of them with a wrong text" in str(only(out, "log"))
    result = os.path.join(d, "result"); first = open(os.path.join(result, "adapter_model.safetensors"), "rb").read()
    assert json.load(open(os.path.join(result, "config_sentence_transformers.json")))["prompts"]["query"] == "Question: " and json.load(open(os.path.join(result, "1_Pooling", "config.json")))["pooling_mode_lasttoken"] and len(json.load(open(os.path.join(result, "modules.json")))) == 3
    code, out = run(d, "--from", "checkpoints/4"); assert code == 0 and [x["loss"] for x in only(out, "step")] == l[4:] and open(os.path.join(result, "adapter_model.safetensors"), "rb").read() == first, out[-1]
    old = os.path.join(work, "earlier"); shutil.rmtree(old, True); shutil.move(result, old)
    alone = step_losses(make("pairs", how | dict(packing=False), form="pairs"))[0]; print("  each text alone", alone); assert near(alone[:3], l[:3], 0.03)
    # It goes on with the adapter and with what stood before its questions.
    after, out = step_losses(make("pairs", how | dict(max_steps=1, query_prompt=None), form="pairs", base=old)); print("  gone on", after); assert after[0] < 0.5 * l[0] and "Question: " in str(only(out, "log"))
    full = step_losses(make("pairs", how | dict(method="full", learning_rate=5e-5, max_steps=4), form="pairs"))[0]; print("  all weights", full); assert full[-1] < full[0]
    # Files whose names lack "model.", as embedding models have them.
    bare = os.path.join(work, "bare"); shutil.rmtree(bare, True); os.makedirs(bare)
    for name in os.listdir(model):
        if name.endswith(".json"): shutil.copy(os.path.join(model, name), bare)
    b = open(os.path.join(model, "model.safetensors"), "rb").read(); n = int.from_bytes(b[:8], "little"); h = json.dumps({k.removeprefix("model."): x for k, x in json.loads(b[8:8 + n]).items()}).encode()
    open(os.path.join(bare, "model.safetensors"), "wb").write(len(h).to_bytes(8, "little") + h + b[8 + n:])
    d = make("pairs", how | dict(max_steps=2), form="pairs", base=bare); same = step_losses(d)[0]; assert same == l[:2], (same, l)
    assert "base_model.model.layers.3.self_attn.q_proj.lora_A.weight" in tensors(os.path.join(d, "result", "adapter_model.safetensors")); shutil.rmtree(bare)
    code, out = run(make("pairs", dict(method="grpo"), form="pairs")); assert code == 1; print("  ", out[-1]["message"])
speak = dict(method="grpo", schedule="constant", warmup_steps=0, batch_size=8, accumulation=2, generations=8, answer_tokens=24, context=160, packing=True, learning_rate=2e-3, system_prompt="Answer in one sentence.")
def grpo():
    # Short answers are worth more: the mean of the rewards rises.
    rules = [dict(kind="length", weight=2, value=10), dict(kind="pattern", weight=0.5, pattern="^\\w+")]
    how = speak | dict(max_steps=12, save_every=6, evaluate_every=1)
    d = make("grpo", how, rewards=rules, held=True); l, out = step_losses(d); m = metrics(out); f = os.path.join(d, "result", "adapter_model.safetensors"); first = open(f, "rb").read()
    print("  ", {k: [round(x, 3) for x in v] for k, v in m.items()}, "ms", [x["ms"] for x in only(out, "step")]); print("  ", [x["text"] for x in only(out, "log")][-4:])
    assert abs(m["KL"][0]) < 1e-6 and m["KL"][-1] > 0 and sum(m["Reward"][-3:]) > 1.15 * sum(m["Reward"][:3]) and max(m["Length of the answers"]) <= 24
    assert all(abs(2 * a + 0.5 * b - c) < 1e-4 for a, b, c in zip(m["Not too long"], m["Matches the pattern"], m["Reward"])) and only(out, "evaluation")[-1]["loss"] == -m["Reward on rows held out"][-1]
    # Going on gives the same bytes, and so does writing more or fewer at once.
    after = step_losses(d, "--from", "checkpoints/6")[0]; assert after == l[6:] and open(f, "rb").read() == first
    d = make("grpo", how | dict(fast_sampling=True, sampling_memory=0.2), rewards=rules, held=True); assert step_losses(d)[0] == l
    for loss in "grpo", "bnpo", "dr_grpo":
        x, out = step_losses(make("grpo", speak | dict(max_steps=2, grpo_loss=loss), dict(lora_kind="pissa") if loss == "grpo" else {}, rewards=rules)); print("  ", loss, x, metrics(out)["KL"]); assert abs(metrics(out)["KL"][0]) < 1e-6
    # What cannot be done has a reason.
    for more, rules, said in (dict(generations=5), rules, "multiple"), ({}, [dict(kind="pattern", weight=1, pattern="(a")], "cannot be read"), ({}, [dict(kind="exact", weight=0)], "weight"), (dict(answer_tokens=150), [dict(kind="exact", weight=1)], "no room"):
        code, out = run(make("grpo", speak | more, rewards=rules)); print("  ", out[-1]["message"]); assert code == 1 and said in out[-1]["message"]
def judge():
    seen = []
    def score(x): seen.append(x); return None if len(seen) == 3 else 1 / (1 + len(x["answer"]) / 20)
    l, out = step_losses(make("judge", speak | dict(max_steps=3), rewards=[dict(kind="judge", weight=1, wants="Short answers are better.")]), judge=score); m = metrics(out); print("  ", m, seen[0])
    assert len(seen) == 48 and seen[0]["wants"] == "Short answers are better." and seen[0]["question"] in [q for q, a in rows] and "gave no number" in str(only(out, "log")) and all(0 < x < 1 for x in m["Reward"])
def events():
    d = make("events", dict(max_steps=3), event_files=True); l = step_losses(d)[0]
    folder = os.path.join(d, "events"); b = open(os.path.join(folder, os.listdir(folder)[0]), "rb").read()
    def crc(x):
        c = 0xffffffff
        for y in x:
            c ^= y
            for _ in range(8): c = c >> 1 ^ (0x82f63b78 if c & 1 else 0)
        c ^= 0xffffffff; return ((c >> 15 | c << 17) + 0xa282ead8) & 0xffffffff
    def fields(x):
        i = 0; o = {}
        def number():
            nonlocal i; v = s = 0
            while True:
                y = x[i]; i += 1; v |= (y & 127) << s; s += 7
                if y < 128: return v
        while i < len(x):
            k = number(); n = {1: 8, 5: 4}.get(k & 7)
            if k & 7 == 0: o[k >> 3] = number(); continue
            n = n or number(); o[k >> 3] = x[i:i + n]; i += n
        return o
    at = 0; got = []
    while at < len(b):
        n = int.from_bytes(b[at:at + 8], "little"); x = b[at + 12:at + 12 + n]
        assert int.from_bytes(b[at + 8:at + 12], "little") == crc(b[at:at + 8]) and int.from_bytes(b[at + 12 + n:at + 16 + n], "little") == crc(x)
        got.append(fields(x)); at += 16 + n
    assert got[0][3] == b"brain.Event:2" and abs(np.frombuffer(got[0][1], np.float64)[0] - time.time()) < 300
    values = [(e[2], fields(fields(e[5])[1])) for e in got[1:]]
    assert [s for s, v in values if v[1] == b"loss"] == [1, 2, 3] and near([float(np.frombuffer(v[2], np.float32)[0]) for s, v in values if v[1] == b"loss"], l, 1e-5)
def practise():
    # The model under an adapter in 8 bits: nearer to 16 bits than 4 are, and it learns.
    near8, near4 = (abs(step_losses(make("eight", dict(method=m, batch_size=4, max_steps=1) | more))[0][0] - step_losses(make("eight", dict(method="lora", batch_size=4, max_steps=1)))[0][0]) for m, more in (("lora", dict(base_precision="8bit")), ("qlora", {})))
    print(f"   8 bits: {near8:.5f} from 16 bits, 4 bits: {near4:.5f}"); assert near8 < near4
    l, out = step_losses(make("eight", dict(method="lora", base_precision="8bit", max_steps=12, batch_size=4))); assert l[-1] < l[0]
    code, out = run(make("eight", dict(method="full", base_precision="8bit"))); assert code == 1 and "All weights learn" in out[-1]["message"]
    # The same steps with and without the rounding; then both as an export would leave them.
    how = dict(method="lora", schedule="constant", warmup_steps=0, batch_size=4, max_steps=24, evaluate_every=1, keep_checkpoints=1)
    def first(folder): return step_losses(make("practise2", dict(method="lora", batch_size=4, max_steps=1, practise_format="int4"), base=folder))[0][0]
    after = {}
    for name, more in dict(plain={}, int4=dict(practise_format="int4"), followed=dict(practise_format="int4", practise_distill=0.5)).items():
        d = make("practise", how | more, held=True); l, out = step_losses(d); m = metrics(out)
        after[name] = first(os.path.join(d, "result")); print(f"   {name}: losses {l[0]:.4f} .. {l[-1]:.4f}, held out {only(out, 'evaluation')[-1]['loss']:.4f}, without rounding {m.get('Loss without rounding', ['-'])[-1]}; exported {after[name]:.4f}")
        if more: assert near([after[name]], [only(out, "evaluation")[-1]["loss"]], 0.03)
        # What it follows is itself, so it comes to the answers later, but it comes.
        assert after[name] < 0.3 * l[0]
    assert after["int4"] < after["plain"]
    l, out = step_losses(make("practise", how | dict(practise_format="int8", max_steps=3), dict(lora_kind="dora", lora_dropout=0.1), held=True)); assert "Dropout is left out" in str(only(out, "log"))
    l, out = step_losses(make("practise", how | dict(method="full", learning_rate=2e-5, practise_format="int4", max_steps=3))); print("   all weights", l); assert l[-1] < l[0]
    for more, said in (dict(method="qlora", practise_format="int4"), "16 bits"), (dict(practise_format="int3"), "cannot be practised"):
        code, out = run(make("practise", how | more)); print("  ", out[-1]["message"]); assert code == 1 and said in out[-1]["message"]
def drafter():
    old = os.path.join(work, "small"); one = os.path.join(work, "one")
    for x in old, one: shutil.rmtree(x, True)
    how = dict(method="lora", schedule="constant", warmup_steps=0, batch_size=4, max_steps=16, drafter=True, drafter_kind="small", drafter_rate=1e-3)
    # Questions of one kind, no two alike; it is measured on some that nobody learned.
    things = "lamp chair kettle drum ladder basket clock anvil barrel mirror saddle piano".split(); towns = "Lisbon Oslo Cairo Lima Dublin Vienna Boston Paris Tokyo Madrid Berlin Rome".split(); colors = "red green blue black white".split()
    said = [(f"How much does the {c} {x} from {y} weigh?", f"The {c} {x} from {y} weighs {5 * (1 + (i + 2 * k) % 9)} pounds.") for i, x in enumerate(things) for y in towns for k, c in enumerate(colors)]
    np.random.default_rng(1).shuffle(said)
    def go(**more):
        d = make("drafter", how | dict(batch_size=8, max_steps=40, context=512, packing=True, drafter_epochs=5, drafter_rows=600) | more, held=True)
        for name, part in ("rows", said[:640]), ("rows-evaluation", said[640:672]): open(os.path.join(d, name + ".jsonl"), "w").write("".join(json.dumps(dict(instruction=str(q), input="", output=str(a))) + "\n" for q, a in part))
        l, out = step_losses(d); assert out[-1] == dict(type="done", stopped=False, result="result")
        x = only(out, "drafter")[0]; print("   losses", l[0], l[-1], x); [print("  ", y["text"]) for y in only(out, "log")[-3:]]
        assert "measured on 32 answers" in str(only(out, "log")) and not only(out, "evaluation"); return os.path.join(d, "drafter"), x, out
    where, x, out = go(); assert x["layers"] == 3 and x["after"] > 0.2 + x["before"] and x["words"] > 1.3
    c, big = (json.load(open(os.path.join(f, "config.json"))) for f in (where, model)); assert c == big | dict(num_hidden_layers=3) and "Loss of the drafter" in metrics(out)
    a, b = tensors(os.path.join(where, "model.safetensors")), tensors(os.path.join(model, "model.safetensors"))
    assert a.keys() == {k for k in b if not k.startswith("model.layers.") or int(k.split(".")[2]) < 3} and (a["model.embed_tokens.weight"] == b["model.embed_tokens.weight"]).all()
    shutil.move(where, old)
    # The same with the engine's own learning rate.
    where, x, out = go(method="qlora", drafter_data="generated", drafter_tokens=2, drafter_rate=0); assert x["ahead"] == 2 and x["after"] > x["before"]
    # The drafter is a model itself: it is trained, and gets a drafter of one layer, which can have none.
    def on(folder):
        d = make("drafter", how | dict(method="full", learning_rate=1e-4, max_steps=2, drafter_epochs=1), base=folder); l, out = step_losses(d); assert out[-1]["result"] == "result"; return os.path.join(d, "drafter"), out
    where, out = on(old); assert only(out, "drafter")[0]["layers"] == 1; shutil.move(where, one)
    where, out = on(one); assert not only(out, "drafter") and not os.path.exists(where) and "only one layer" in str(only(out, "log")); print("  ", only(out, "log")[-1]["text"])
    # Stopped early: no drafter, and a result.
    code, out = run(make("drafter", how | dict(max_steps=1000)), stop_at=2, stop=dict(type="stop", save=True)); assert code == 0 and out[-1]["result"] == "result" and not only(out, "drafter")
    for x in old, one: shutil.rmtree(x)
def export(name, *more):
    """GGUF files `name`-TYPE.gguf in the folder `out`."""
    out = os.path.join(work, "out"); os.makedirs(out, exist_ok=True)
    p = subprocess.Popen([os.path.join(tools, "export_model"), "--out", out, "--name", name, "--replace", *more], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    said = [json.loads(x) for x in p.stdout]; assert p.wait() == 0, said[-1]
    print("  ", [(os.path.basename(x["path"]), x["bytes"]) for x in said if x["ev"] == "file"])
def answers(file, asked, *more, turns=1):
    """What the decoder says of itself, its answers, tokens a second and tokens a pass."""
    p = subprocess.Popen([os.path.join(tools, "decoder_engine"), "--model", os.path.join(work, "out", file), "--context", "1024", "--threads", "8", *([] if card else ["--card", "0"]), *more], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    def next(*kinds):
        while True:
            x = json.loads(p.stdout.readline()); assert x["ev"] != "error", x
            if x["ev"] in kinds: return x
    try:
        ready = next("ready"); said = []; ms = wrote = right = 0
        for i, q in enumerate(asked * turns):
            p.stdin.write(json.dumps(dict(op="generate", id=i + 1, messages=[dict(role="user", content=q)], temperature=0, max_tokens=150, thinking=False)).encode() + b"\n"); p.stdin.flush()
            text = ""
            while (x := next("delta", "done"))["ev"] == "delta": text += x["text"]
            said.append(text); ms += x["decode_ms"]; wrote += x["output_tokens"]; right += x.get("guessed_right", 0)
        assert said == said[:len(asked)] * turns, "an answer changed from one turn to the next"
        p.stdin.close(); assert p.wait(30) == 0
        return ready, said[:len(asked)], 1000 * wrote / max(ms, 1), wrote / (wrote - right)
    finally: p.kill()
def draft():
    # Longer answers of one kind, so that there is something to measure.
    things = "lamp chair kettle drum ladder basket clock anvil barrel mirror saddle piano".split(); towns = "Lisbon Oslo Cairo Lima Dublin Vienna Boston Paris Tokyo Madrid Berlin Rome".split(); colors = "red green blue black white".split()
    said = [(f"What do you know of the {c} {x} from {y}?", f"The {c} {x} from {y} weighs {5 * (1 + (i + 2 * k) % 9)} pounds. It was made in {y} by a small workshop near the harbour, and the {c} paint was put on by hand. Whoever carries the {x} home should bring a friend, a strong rope and a warm coat.")
            for i, x in enumerate(things) for y in towns for k, c in enumerate(colors)]
    np.random.default_rng(1).shuffle(said)
    d = make("drafter", dict(method="lora", schedule="constant", warmup_steps=0, batch_size=8, max_steps=40, context=512, packing=True, drafter=True, drafter_kind="small", drafter_rate=1e-3, drafter_epochs=5, drafter_rows=400), held=True)
    for name, part in ("rows", said[:640]), ("rows-evaluation", said[640:672]): open(os.path.join(d, name + ".jsonl"), "w").write("".join(json.dumps(dict(instruction=str(q), input="", output=str(a))) + "\n" for q, a in part))
    try:
        l, out = step_losses(d); x = only(out, "drafter"); print("   losses", l[0], l[-1], x); assert x, only(out, "log")[-1]
        types = "F16", "Q8_0"
        export("big", "--source", model, "--adapter", os.path.join(d, "result"), "--type", ",".join(types)); export("small", "--source", os.path.join(d, "drafter"), "--type", ",".join(types))
        # Three questions that nobody learned.
        asked = [str(q) for q, _ in said[640:643]]; begins = [str(a).split(" weighs")[0] for _, a in said[640:643]]
        for t in types:
            big, small = f"big-{t}.gguf", os.path.join(work, "out", f"small-{t}.gguf")
            _, words, slow, _ = answers(big, asked, turns=4)
            ready, same, fast, each = answers(big, asked, "--draft", small, turns=4)
            _, again, forced, most = answers(big, asked, "--draft", small, "--guess-always")
            print(f"   {t}: {slow:.0f} tokens a second; with the drafter {fast:.0f}, {fast / slow:.2f} times, {each:.2f} tokens a pass; guessing always {forced:.0f}, {most:.2f} a pass"); [print("     ", y) for y in words]
            assert ready["draft"]["layers"] == x[0]["layers"] and (not card or ready["draft"]["card_layers"] == x[0]["layers"]), ready["draft"]
            assert same == words and again == words, (words, same, again)
            assert all(w.startswith(b) for w, b in zip(words, begins)) and most > 1.5
            # Guesses that do not pay are left out, so they never cost much.
            assert fast > 0.9 * slow
    finally: shutil.rmtree(os.path.join(work, "out"), True)
def file():
    # Practised in 8 bits: the file for it says what was learned.
    try:
        how = dict(method="lora", schedule="constant", warmup_steps=0, batch_size=4)
        d = make("practise", how | dict(max_steps=24, evaluate_every=1, practise_format="int8"), held=True); l, out = step_losses(d); held = only(out, "evaluation")[-1]["loss"]
        export("practised", "--source", model, "--adapter", os.path.join(d, "result"), "--type", "Q8_0")
        after = step_losses(make("practise2", how | dict(max_steps=1), base=os.path.join(work, "out", "practised-Q8_0.gguf")))[0][0]
        words = answers("practised-Q8_0.gguf", [q for q, _ in rows])[1]
        print(f"   practised int8: losses {l[0]:.4f} .. {l[-1]:.4f}, held out {held:.4f}; the Q8_0 file {after:.4f}", words)
        assert after < 2 * held + 0.01 and words == [a for _, a in rows]
    finally: shutil.rmtree(os.path.join(work, "out"), True)
def heads():
    # A head that reads what the model makes: taught, exported, and in the chat the answers stay the same.
    things = "lamp chair kettle drum ladder basket clock anvil barrel mirror saddle piano".split(); towns = "Lisbon Oslo Cairo Lima Dublin Vienna Boston Paris Tokyo Madrid Berlin Rome".split(); colors = "red green blue black white".split()
    said = [(f"What do you know of the {c} {x} from {y}?", f"The {c} {x} from {y} weighs {5 * (1 + (i + 2 * k) % 9)} pounds. It was made in {y} by a small workshop near the harbour, and the {c} paint was put on by hand.") for i, x in enumerate(things) for y in towns for k, c in enumerate(colors)]
    np.random.default_rng(1).shuffle(said); kind = json.load(open(os.path.join(model, "config.json")))["model_type"]
    try:
        for which in ["eagle3"] + ["dspark"] * (kind == "qwen3"):
            d = make("heads", dict(method="lora", schedule="constant", warmup_steps=0, batch_size=8, max_steps=40, context=512, packing=True, drafter=True, drafter_kind=which, drafter_epochs=3, drafter_rows=300), held=True)
            for name, part in ("rows", said[:320]), ("rows-evaluation", said[640:656]): open(os.path.join(d, name + ".jsonl"), "w").write("".join(json.dumps(dict(instruction=str(q), input="", output=str(a))) + "\n" for q, a in part))
            l, out = step_losses(d); x = only(out, "drafter"); assert x, only(out, "log")[-1]
            print("  ", x[0]); assert x[0]["kind"] == which and x[0]["after"] > 0.2 + x[0]["before"]
            export("big", "--source", model, "--adapter", os.path.join(d, "result"), "--type", "F16"); export("head", "--source", os.path.join(d, "drafter"), "--type", "Q8_0")
            asked = [str(q) for q, _ in said[640:643]]; _, words, slow, _ = answers("big-F16.gguf", asked, turns=2)
            for path in os.path.join(d, "drafter"), os.path.join(work, "out", "head-Q8_0.gguf"):
                ready, same, fast, each = answers("big-F16.gguf", asked, "--draft", path, "--guess-always", turns=2)
                print(f"   {which}: {slow:.0f} tokens a second, with it {fast:.0f}, {each:.2f} tokens a pass"); assert ready["draft"]["name"] == dict(eagle3="EAGLE-3", dspark="DSpark")[which] and same == words and each > 1.3, (words, same)
    finally: shutil.rmtree(os.path.join(work, "out"), True)
def practised():
    # What was practised is what the export holds: matrix by matrix, and in the loss of the file.
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__))); import train_practise_reference as anew
    how = dict(method="lora", schedule="constant", warmup_steps=0, batch_size=4, max_steps=24, evaluate_every=1); losses = {}
    try:
        for name, kind, more, lora in ("plain", "Q4_0", {}, {}), ("int4", "Q4_0", dict(practise_format="int4"), {}), ("int8", "Q8_0", dict(practise_format="int8"), {}), ("dora", "Q4_0", dict(practise_format="int4"), dict(lora_kind="dora")), ("full", "Q4_0", dict(practise_format="int4", method="full", learning_rate=2e-5, max_steps=2), {}):
            d = make("practise", how | more, lora, held=True); l, out = step_losses(d); held = only(out, "evaluation")[-1]["loss"]; result = os.path.join(d, "result"); note = os.path.join(result, "sbai-training.json")
            assert os.path.exists(note) == bool(more) and (not more or json.load(open(note)) == dict(practised=kind))
            source = ["--source", result] if name == "full" else ["--source", model, "--adapter", result]; pair = (result, "-") if name == "full" else (model, result)
            export("practised-" + name, *source, "--type", kind); file = os.path.join(work, "out", f"practised-{name}-{kind}.gguf")
            compared, wrong, learned = anew.check(*pair, file, lambda x: print("  ", x)); assert compared > 0 and wrong == 0 and (learned > 0 or name == "full")
            p = subprocess.run([os.path.join(tools, "train_practise_check"), *pair, file], capture_output=True, text=True); print("  ", p.stderr.strip().replace("\n", "\n   ")); assert p.returncode == 0
            if name == "full": continue
            # The word table is written in 6 or 8 bits and nobody practised that: a little is lost there.
            after = losses[name] = step_losses(make("practise2", dict(how, max_steps=1, evaluate_every=0), base=file))[0][0]
            print(f"   {name}: {l[0]:.4f} .. {l[-1]:.4f}, held out {held:.4f}; the {kind} file {after:.4f}")
            if more: assert abs(after - held) < 0.1 * held + 0.01
        assert losses["int4"] < losses["plain"]
        # The kinds of safetensors, against the folder that the export writes.
        for name, word, kind, more, lora in ("fp8", "fp8", "FP8", {}, {}), ("rows", "int8_rows", "INT8", {}, dict(lora_kind="dora")), ("groups", "int4_groups", "INT4", {}, {}), ("nvfp4", "nvfp4", "NVFP4-W4A16", {}, {}), ("mxfp4", "mxfp4", "MXFP4", dict(method="full", learning_rate=2e-5, max_steps=2), {}), ("mxfp8", "mxfp8", "MXFP8", {}, {}):
            d = make("practise", how | more | dict(practise_format=word), lora, held=True)
            code, out = run(d)
            if code and "groups of this small format" in out[-1]["message"]: print("  ", word, out[-1]["message"]); continue
            assert code == 0, out[-1]; result = os.path.join(d, "result"); assert json.load(open(os.path.join(result, "sbai-training.json"))) == dict(practised=kind)
            full = name == "mxfp4"; folder = os.path.join(work, "out", "small-" + name)
            p = subprocess.run([os.path.join(tools, "export_model"), "--source", result if full else model, *([] if full else ["--adapter", result]), "--out", folder, "--name", name, "--replace", "--method", "merged", "--weights", kind], capture_output=True, text=True, stdin=subprocess.DEVNULL); assert p.returncode == 0, p.stdout[-600:]
            p = subprocess.run([os.path.join(tools, "train_practise_check"), *((result, "-") if full else (model, result)), folder, word], capture_output=True, text=True); print("  ", word, p.stderr.strip().replace("\n", "\n   ")); assert p.returncode == 0
    finally: shutil.rmtree(os.path.join(work, "out"), True)
def taken():
    # A checkpoint as a result is what a run of so many steps ends with, and nothing else is touched.
    def bytes_of(d, name, file): return open(os.path.join(d, name, file), "rb").read()
    for kind, more, lora, file in ("adapter", {}, {}, "adapter_model.safetensors"), ("pissa", {}, dict(lora_kind="pissa"), "adapter_model.safetensors"), ("full", dict(method="full", learning_rate=2e-5), {}, "model.safetensors"):
        how = dict(schedule="constant", warmup_steps=0) | more
        short = make("taken-short", how | dict(max_steps=3), lora); step_losses(short)
        d = make("taken", how | dict(max_steps=6, save_every=3), lora); step_losses(d); whole = bytes_of(d, "result", file); t = time.time()
        code, out = run(d, "--from", "checkpoints/3", "--only-result"); assert code == 0 and out[-1] == dict(type="done", stopped=False, result="result-3") and not only(out, "step"), out[-1]
        print(f"   {kind}: {time.time() - t:.1f} s"); assert bytes_of(d, "result-3", file) == bytes_of(short, "result", file) and bytes_of(d, "result", file) == whole != bytes_of(d, "result-3", file)
    code, out = run(d, "--from", "checkpoints/4", "--only-result"); assert code == 1 and out[-1]["type"] == "error" and not os.path.exists(os.path.join(d, "result-4"))
def after():
    # Several runs in one process, as jobs that wait are done: each gives the bytes that it gives alone.
    how = dict(max_steps=3); kinds = dict(small=(how, dict(lora_rank=4)), large=(how | dict(context=256, learning_rate=5e-4), dict(lora_rank=32, lora_alpha=64)), dora=(how, dict(lora_kind="dora")), wide=(how | dict(method="lora"), {}))
    def bytes_of(d): return open(os.path.join(d, "result", "adapter_model.safetensors"), "rb").read()
    alone = {}; slow = {}
    for k, x in kinds.items():
        t = time.time(); d = make("after-" + k, *x); l, out = step_losses(d); alone[k] = bytes_of(d); assert len(alone[k]) > 1000 and not only(out, "ready"); slow[k] = time.time() - t
    assert len(set(alone.values())) == len(kinds)
    order = ["small", "large", "small", "dora", "wide", "wide", "small"]; same = [False, True, True, True, False, True, False]
    places = [make(f"after-{i}", *kinds[k]) for i, k in enumerate(order)]
    p = subprocess.Popen([exe, "--run", places[0], "--wait", *device], stdin=subprocess.PIPE, stdout=subprocess.PIPE, cwd=work)
    def tell(x): p.stdin.write(json.dumps(x).encode() + b"\n"); p.stdin.flush()
    def hear(last):
        out = []
        while not out or out[-1]["type"] not in (last, "error"):
            line = p.stdout.readline(); assert line, (p.wait(), out[-3:]); out.append(json.loads(line))
        assert out[-1]["type"] == last, out[-1]; return out
    try:
        tell(dict(type="go"))
        for i, k in enumerate(order):
            t = time.time()
            if i: tell(dict(type="run", folder=places[i])); tell(dict(type="go"))
            out = hear("ready"); assert out[-2] == dict(type="done", stopped=False, result="result")
            kept = "still on the card" in str(only(out, "log")); print(f"   {k}: {time.time() - t:.1f} s, alone {slow[k]:.1f} s; {'the model was there' if kept else 'the model was loaded'}")
            assert bytes_of(places[i]) == alone[k], k
            assert not card or kept == same[i], (i, k, kept)
        # Going on from a checkpoint works there as well, and a run that is stopped ends the process.
        d = make("after-on", how | dict(max_steps=6, save_every=3, keep_checkpoints=0), dict(lora_rank=4)); l, out = step_losses(d); whole = bytes_of(d); shutil.rmtree(os.path.join(d, "result"))
        tell({"type": "run", "folder": d, "from": "checkpoints/3"}); hear("ready"); assert bytes_of(d) == whole
        tell(dict(type="run", folder=make("after-stop", how | dict(max_steps=1000), dict(lora_rank=4)))); hear("step"); tell(dict(type="stop", save=False)); hear("done"); assert p.wait(60) == 0 and p.stdout.read() == b""
        # The studio wants no more: nothing stays.
        p = subprocess.Popen([exe, "--run", make("after-0", *kinds["small"]), "--wait", *device], stdin=subprocess.PIPE, stdout=subprocess.PIPE, cwd=work); hear("ready"); p.stdin.close(); assert p.wait(30) == 0
        # A run that fails says so once, and the process ends.
        p = subprocess.Popen([exe, "--run", make("after-0", dict(practise_format="int3", method="lora")), "--wait", *device], stdin=subprocess.PIPE, stdout=subprocess.PIPE, cwd=work); out = p.stdout.read().splitlines(); assert p.wait(30) == 1 and json.loads(out[-1])["type"] == "error"
    finally: p.kill()
def together():
    # Several adapters over one base in one pass: each learns what it learns alone, on the processor to the last byte.
    how = dict(max_steps=5)
    kinds = [((how, dict(lora_rank=8)), {}), ((how | dict(max_steps=3, batch_size=3, learning_rate=5e-4, seed=7), dict(lora_rank=17, lora_kind="rslora")), {}),
             ((how | dict(packing=True, context=64, save_every=2, keep_checkpoints=0, schedule="constant"), dict(lora_rank=4, lora_alpha=4)), dict(form="text")), ((dict(limit="epochs", epochs=3, answers_only=False), dict(lora_rank=16)), {})]
    path = lambda d: os.path.join(d, "result", "adapter_model.safetensors")
    def bytes_of(d): return open(path(d), "rb").read()
    mine = lambda out, k, kind: [x for x in out if x.get("run") == k and x["type"] == kind]
    def begin(dirs, *more):
        p = subprocess.Popen([exe, "--run", dirs[0], *[x for d in dirs[1:] for x in ("--with", d)], *device, *more], stdin=subprocess.PIPE, stdout=subprocess.PIPE, cwd=work); tell(p, dict(type="go")); return p
    def tell(p, x): p.stdin.write(json.dumps(x).encode() + b"\n"); p.stdin.flush()
    def hear(p, until=None, do=None):
        out = []
        for line in p.stdout:
            x = json.loads(line); out.append(x)
            if do: do(p, x)
            if x["type"] == until: return out
        return out
    alone = []; slow = 0
    for i, (x, more) in enumerate(kinds): t = time.time(); d = make(f"together-alone{i}", *x, **more); l, _ = step_losses(d); slow += time.time() - t; alone.append((l, bytes_of(d), tensors(path(d))))
    assert len({x[1] for x in alone}) == len(kinds)
    def same(dirs, out, which):
        for k, (d, i) in enumerate(zip(dirs, which)):
            l, whole, a = alone[i]; got = [x["loss"] for x in mine(out, k, "step")]; b = tensors(path(d)); assert a.keys() == b.keys() and len(a) > 0
            if not card: assert got == l and bytes_of(d) == whole, (k, got, l); continue
            off = max(np.linalg.norm(a[x] - b[x]) / np.linalg.norm(a[x]) for x in a); print(f"   {k}: {'the same bytes' if bytes_of(d) == whole else f'off by {off:.1e} at most'}, losses {got}, alone {l}")
            assert near(got, l, 0.02) and off < 0.1, k
    many = [make(f"together{i}", *x, **more) for i, (x, more) in enumerate(kinds)]
    t = time.time(); p = begin(many, "--wait"); out = hear(p, "ready"); print(f"   {len(many)} together {time.time() - t:.1f} s, one by one {slow:.1f} s; ", [x["text"] for x in only(out, "log") if "learn together" in x["text"]])
    assert out[-1]["type"] == "ready" and "learn together" in str(out) and "one after the other" not in str(out), out[-3:]
    for k in range(4): assert [x["stopped"] for x in mine(out, k, "done")] == [False] and len(mine(out, k, "begin")) == 1
    assert [x["step"] for x in mine(out, 2, "checkpoint")] == [2, 4, 5]; same(many, out, range(4))
    # The next two in the same process, in another order; then one alone.
    pair = [make(f"together{i}", *kinds[i][0], **kinds[i][1]) for i in (3, 1)]; tell(p, dict(type="run", folder=pair[0], **{"with": pair[1:]})); out = hear(p, "ready"); same(pair, out, (3, 1)); assert not card or "still on the card" in str(out)
    d = make("together0", *kinds[0][0]); tell(p, dict(type="run", folder=d)); out = hear(p, "ready"); assert bytes_of(d) == alone[0][1] and not any("run" in x for x in out)
    p.stdin.close(); assert p.wait(30) == 0
    # One is stopped, the other goes on.
    pair = [make("together0", *kinds[0][0]), make("together1", how | dict(max_steps=1000))]
    out = hear(begin(pair), do=lambda p, x: x["type"] == "step" and x["run"] == 1 and x["step"] == 2 and tell(p, dict(type="stop", save=True, run=1)))
    assert mine(out, 1, "done") == [dict(run=1, type="done", stopped=True, result="result")] and mine(out, 0, "done")[0]["stopped"] is False and len(mine(out, 1, "step")) < 1000; same(pair[:1], out, [0]); assert os.path.exists(path(pair[1]))
    # All are stopped.
    pair = [make(f"together{i}", how | dict(max_steps=1000)) for i in range(2)]; p = begin(pair); out = hear(p, do=lambda p, x: x["type"] == "step" and x["run"] == 1 and x["step"] == 2 and tell(p, dict(type="stop", save=False)))
    assert p.wait(60) == 0 and [x["stopped"] for x in only(out, "done")] == [True, True] and not any(os.path.exists(path(d)) for d in pair)
    # What does not go together, or does not fit, is trained one after the other, with the same bytes.
    def apart(dirs, why, which):
        out = hear(begin(dirs)); text = [x["text"] for x in only(out, "log") if "one after the other" in x["text"]]; print("  ", text); assert len(text) == 1 and why in text[0]
        for k, i in enumerate(which): assert [x["stopped"] for x in mine(out, k, "done")] == [False] and (i is None or bytes_of(dirs[k]) == alone[i][1])
    apart([make("together0", *kinds[0][0]), make("together1", how, dict(lora_dropout=0.1))], "dropout", (0, None))
    if card: apart([make("together0", kinds[0][0][0] | dict(memory_budget=0.2), kinds[0][0][1]), make("together1", kinds[3][0][0] | dict(memory_budget=0.2), kinds[3][0][1])], "graphics memory", (0, 3))
    # One that cannot be done says so, and the others go on.
    three = [make("together0", *kinds[0][0]), make("together1", dict(method="nonsense")), make("together2", *kinds[3][0])]; p = begin(three); out = hear(p); assert p.wait(60) == 1 and len(mine(out, 1, "error")) == 1 and "learn together" in str(out)
    same([three[0]], out, [0]); same([three[2]], [x | dict(run=0) for x in out if x.get("run") == 2], [3]); print("  ", mine(out, 1, "error")[0]["message"])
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
    code, out, same = go(offload="auto", memory_budget=(need + 4) / 1024, recompute="ram"); assert same == first and "inputs of the layers wait in RAM" in str(only(out, "log"))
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

def cards():
    # The same card named several times counts as several that share its memory.
    usual = dict(method="lora", max_steps=4, batch_size=2, learning_rate=5e-4, warmup_steps=0, schedule="constant")
    def go(ways, n=0, more={}, lora={}, **how):
        d = make("cards", usual | more | dict(devices="one") | ways | (dict(cards=["0"] * n) if n else {}), lora, **how)
        l, out = step_losses(d); x = only(out, "cards")
        if n > 1: assert len(x) == 1 and len(x[0]["list"]) == n and {g["index"] for g in only(out, "gpu")} <= set(range(n)), x
        else: assert not x
        return l, open(os.path.join(d, "result", "model.safetensors" if (usual | more)["method"] == "full" else "adapter_model.safetensors"), "rb").read(), out, d
    dropped = dict(lora_dropout=0.1)
    for ways, n in (dict(devices="layers"), 2), (dict(devices="layers"), 3), (dict(devices="pipeline"), 2), (dict(devices="copies"), 2), (dict(devices="sharded"), 2), (dict(devices="custom", layout="copies=2, layers=2"), 4):
        one, first = go({}, lora=dropped)[:2]
        l, last, out, d = go(ways, n, dict(save_every=2), dropped)
        x = only(out, "cards")[0]; print(f"  {x['layout']}: {l}; on one card {one}; {'the same bytes' if last == first else 'other bytes'}; layers {[(c['copy'], c['first'], c['layers']) for c in x['list']]}")
        # A line for each copy in a step: nothing is added up in another order.
        assert l == one and last == first
        code, out = run(d, "--from", "checkpoints/2"); assert code == 0 and [x["loss"] for x in only(out, "step")] == l[2:], out[-1]
        assert open(os.path.join(d, "result", "adapter_model.safetensors"), "rb").read() == first
    # More lines than copies, and all weights: the last bits may differ.
    whole = dict(method="full", learning_rate=5e-5, batch_size=4)
    one = go({}, more=whole)[0]
    for ways, n in (dict(devices="copies"), 2), (dict(devices="layers"), 2), (dict(devices="pipeline"), 2), (dict(devices="sharded"), 2), (dict(devices="sharded", shard_table=True), 2), (dict(devices="sharded", shard_table=True, optimizer="adamw", offload_optimizer=True), 2):
        want = go(dict(optimizer="adamw"), more=whole)[0] if "optimizer" in ways else one
        l, _, out, _ = go(ways, n, whole); x = only(out, "cards")[0]
        print(f"  all weights, {x['layout']}{', rows of the table' if x['table_rows'] else ''}: {l}; on one card {want}; MB {[c['bytes'] >> 20 for c in x['list']]}")
        assert near(l, want, 5e-3) and x["table_rows"] == ("shard_table" in ways)
    # Other things to learn, with copies.
    for form, more in ("preference", dict(method="preference", preference_method="dpo", beta=0.1)), ("labelled", dict(method="preference", preference_method="kto", beta=0.1)), ("pairs", {}):
        one, l = (go(ways, n, more | dict(batch_size=4, evaluate_every=0.5), form=form, held=True) for ways, n in (({}, 0), (dict(devices="copies"), 2)))
        # Two lines a copy: added up in another order, so the last bits differ, and AdamW makes a whole step of the smallest
        # gradient. After one step no weight is off by 1e-6 (measured), after three the loss by half a percent.
        print(f"  {form}: {l[0]}, on one card {one[0]}"); assert near(l[0][:2], one[0][:2], 1e-5) and near(l[0], one[0], 2e-2)
        # A line for each copy: the same order, the same bytes.
        each = go(dict(devices="copies"), 4, more | dict(batch_size=4, evaluate_every=0.5), form=form, held=True); print(f"    a line for each copy: {'the same bytes' if each[1] == one[1] else 'other bytes'}")
        if form != "pairs": assert each[0] == one[0] and each[1] == one[1]
        e, w = ([x["loss"] for x in only(o[2], "evaluation")] for o in (l, one)); print(f"    held out: {e}, on one card {w}"); assert near(e, w, 2e-2)
    # What cannot be, in words.
    for ways, n, word in (dict(devices="custom", layout=""), 2, "for example"), (dict(devices="custom", layout="copies=3"), 2, "takes 3"), (dict(devices="custom", layout="tensor=2"), 2, "cannot be shared out"), (dict(devices="copies", batch_size=1), 2, "line of its own"), (dict(devices="copies", shard_table=True), 2, "word table"), (dict(devices="sharded", shard_table=True), 2, "Full"):
        code, out = run(make("cards", usual | ways | dict(cards=["0"] * n))); print("  ", out[-1].get("message")); assert code == 1 and word in out[-1]["message"], out[-1]
    # With one card nothing is shared out, and the run says so.
    code, out = run(make("cards", usual | dict(devices="copies", cards=["0"], max_steps=1))); assert code == 0 and "nothing is shared out" in str(only(out, "log"))
def decide():
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__))); import train_decide_reference as anew
    things = "lamp chair kettle drum ladder basket clock anvil barrel mirror saddle piano".split(); towns = "Lisbon Oslo Cairo Lima Dublin Vienna Boston Paris".split()
    team = dict(type="choice", instructions="Which team answers?", criteria=dict(sales=None, support="Something is broken", billing="Money and invoices"))
    angry = dict(type="noul", instructions="Is something broken?"); near_by = dict(type="score", instructions="How soon must it be done?", criteria=["it can wait", "this week", "today"])
    ways = [("How much would a {} for my house in {} cost?", "sales", 0), ("The {} that came to {} yesterday has a crack in it.", "support", 2), ("The invoice for the {} in {} has a wrong address.", "billing", 1)]
    said = [(w[0].format(x, y), w) for x in things for y in towns for w in ways]; np.random.default_rng(2).shuffle(said)
    def asked(part, only_team=False):
        o = []
        for i, (s, w) in enumerate(part):
            q, a = [(team, w[1]), (angry, w[1] == "support"), (near_by, w[2])][0 if only_team else i % 3]; o.append(q | dict(state=str(s) if i % 5 else dict(text=str(s), count=i), answer=a))
        return o
    how = dict(method="lora", schedule="constant", warmup_steps=0, batch_size=4, context=256, learning_rate=1e-3, max_steps=1, packing=True)
    c = json.load(open(os.path.join(model, "config.json"))); c = c.get("text_config", c); matrices = sum(8 if x == "linear_attention" else 7 for x in c.get("layer_types") or [""] * c["num_hidden_layers"]); states = "linear_attention" in (c.get("layer_types") or [])
    names = lambda d: [os.path.join(d, "result", *x) for x in (["adapter_model.safetensors"], ["sbai-decision.json"], ["additional_chat_templates", "systemone.jinja"])]
    def off(a, template, part):
        """The mean loss and how many are right, by transformers."""
        p = [a(template, x) for x in part]; at = [anew.place(x, x["answer"]) for x in part]; assert len(p) > 0
        return -np.mean([np.log(x[i]) for x, i in zip(p, at)]), np.mean([x.index(max(x)) == i for x, i in zip(p, at)])
    # The first loss, of all three types and of a state that is JSON.
    first = asked(said[:9]); d = make("decide", how | dict(batch_size=9, packing=False, shuffle_options=False), form="decision", data=(first,))  # (joined, a step may end amid a pass and weigh rows unevenly)
    l, out = step_losses(d); template = open(names(d)[2], encoding="utf8").read(); before = anew.Answers(model)
    want = off(before, template, first)[0]; print(f"  first loss {l[0]:.6f}, by transformers {want:.6f}"); assert abs(l[0] - want) < (0.03 if card else 2e-3)
    # What was not learned is answered right, as transformers reads the result.
    learn, held = asked(said[:216]), asked(said[216:276])
    how |= dict(batch_size=8, max_steps=60, save_every=30, evaluate_every=0.5)
    d = make("decide", how, form="decision", data=(learn, held)); l, out = step_losses(d); m = metrics(out); e = [x["loss"] for x in only(out, "evaluation")]
    note = json.load(open(names(d)[1])); print("  losses", l[0], "..", l[-1], "held out", e, m["Right answers, rows held out"], note)
    after = anew.Answers(model, os.path.join(d, "result")); mine, right = off(after, template, held); print(f"  held out, by transformers: loss {mine:.4f}, right {right:.3f}, {after.added} matrices"); assert after.added == matrices
    assert abs(e[-1] - mine) < (0.05 if card else 5e-3) and abs(note["checked"]["right"] - right) < 0.04 and note["checked"]["rows"] == 60 and right > 0.8 and e[-1] < 0.6 * off(before, template, held)[0]
    assert note["type"] == "openjev" and note["types"] == ["choice", "score", "noul"] and note["question"] is None and all(0.5 <= x <= 10 for x in note["temperature"].values()) and open(names(d)[2], encoding="utf8").read() == template
    # On from the middle: the same bytes.
    was = [open(x, "rb").read() for x in names(d)]; again = step_losses(d, "--from", "checkpoints/30")[0]; assert again == l[30:] and [open(x, "rb").read() for x in names(d)] == was
    old = os.path.join(work, "earlier"); shutil.rmtree(old, True); shutil.copytree(os.path.join(d, "result"), old)
    # It goes on with the adapter, and texts put together change nothing.
    for packed in True, False: d = make("decide", how | dict(packing=packed, max_steps=1, batch_size=2, shuffle_options=False), base=old, form="decision", data=(held[:2],)); print("  gone on", (x := step_losses(d)[0])); assert abs(x[0] - off(after, template, held[:2])[0]) < (0.05 if card else 5e-3)
    # One question in the settings, its options from the answers or typed, and an old table of texts and labels.
    plain = [dict(state=x["state"], answer=x["answer"]) for x in asked(said[:48], True)]
    for more, options in ({}, 3), (dict(options="sales; support: Something is broken; billing; nobody"), 4):
        d = make("decide", how | dict(max_steps=2, question="Which team answers?") | more, form="decision", data=(plain,)); out = step_losses(d)[1]; note = json.load(open(names(d)[1]))
        print("  ", note["question"]); assert note["question"]["instructions"] == "Which team answers?" and set(note["question"]["criteria"]) >= {"sales", "support", "billing"} and len(note["question"]["criteria"]) == options and note["types"] == ["choice"] and note["checked"] is None and set(note["temperature"].values()) == {1}
    # All weights but the matrix that reads the answers. Of Qwen3.5 only adapters can learn.
    if states or not os.path.exists(os.path.join(model, "model.safetensors")): print("   that all weights learn is not looked at with this model")
    else:
        d = make("decide", how | dict(method="full", learning_rate=2.5e-5, max_steps=8), form="decision", data=(learn, held[:24])); l, out = step_losses(d); a, b = tensors(os.path.join(d, "result", "model.safetensors")), tensors(os.path.join(model, "model.safetensors"))
        print("  all weights", l); assert only(out, "evaluation")[-1]["loss"] < only(out, "evaluation")[0]["loss"] and (a["model.embed_tokens.weight"] == b["model.embed_tokens.weight"]).all() and (a["model.layers.5.mlp.up_proj.weight"] != b["model.layers.5.mlp.up_proj.weight"]).any()
    # What cannot be done has a reason.
    for more, lora, said_ in (dict(method="pretrain"), {}, "needs rows with text"), (dict(practise_format="int4"), {}, "practise"), (dict(options="one"), {}, "options"), ({}, dict(lora_modules=["q_proj", "lm_head"]), "lm_head"), (dict(context=20), {}, "longer than the context"):
        d = make("decide", how | more, lora, form="decision", data=(learn[:8],)); code, out = run(d); print("  ", out[-1]["message"]); assert code == 1 and said_ in out[-1]["message"]
    # The file for others holds how it is asked, and is the same model.
    if not os.path.exists(os.path.join(tools, "export_model.exe")): print("   no export_model: its GGUF is not looked at"); return
    if states: print("   the GGUF of a model with states is not looked at: it cannot be trained from"); return
    export("decide", "--source", model, "--adapter", old, "--type", "F16"); file = os.path.join(work, "out", "decide-F16.gguf")
    d = make("decide", how | dict(max_steps=1, shuffle_options=False), base=file, form="decision", data=(held[:8],)); x = step_losses(d)[0]; print("  out of the GGUF", x); assert abs(x[0] - off(after, template, held[:8])[0]) < (0.05 if card else 0.01)
    import train_practise_reference; keys = train_practise_reference.boxes(file, True); kind = keys["general.architecture"]; assert keys[kind + ".decision.type"] == "openjev" and keys["tokenizer.chat_template.systemone"] == template and json.loads(keys["sbai.decision"])["checked"]["rows"] == 60 and "systemone" in keys["tokenizer.chat_templates"]
    shutil.rmtree(os.path.join(work, "out"), True)
def sees():
    import struct, zlib
    colours = dict(red=(220, 30, 30), green=(30, 180, 60), blue=(40, 60, 220), yellow=(230, 210, 40))
    def png(rgb, w, h):
        part = lambda k, x: struct.pack(">I", len(x)) + k + x + struct.pack(">I", zlib.crc32(k + x))
        return b"\x89PNG\r\n\x1a\n" + part(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) + part(b"IDAT", zlib.compress((b"\0" + bytes(rgb) * w) * h)) + part(b"IEND", b"")
    def folder(name, training={}, lora={}, base=None, text=False, bad=False, flag=True):
        d = make(name, dict(method="qlora", max_steps=6, context=512, picture_size=256, save_every=3, batch_size=4, learning_rate=5e-4) | training, lora, base=base)
        c = json.load(open(os.path.join(d, "config.json"))); c["dataset"] = dict(form="chat", pictures=flag, folder=os.path.join(d, "pictures"))
        os.makedirs(c["dataset"]["folder"]); json.dump(c, open(os.path.join(d, "config.json"), "w"))
        out = []
        for i, (k, rgb) in enumerate(colours.items()):
            open(os.path.join(d, "pictures", k + ".png"), "wb").write(png(rgb, 320, 160))
            shown = [] if text else [dict(type="image", image=k + ".png")]
            out.append(dict(messages=[dict(role="user", content=shown + [dict(type="text", text="Which flag of Ombria is it?")]), dict(role="assistant", content=f"The {k} flag of the {['north', 'south', 'east', 'west'][i]}.")]))
        if bad: out.append(dict(images=["gone.png"], messages=[dict(role="user", content="What?"), dict(role="assistant", content="That.")]))
        open(os.path.join(d, "rows.jsonl"), "w").write("".join(json.dumps(x) + "\n" for x in out))
        return d
    names = lambda d: list(tensors(os.path.join(d, "result", "adapter_model.safetensors")))
    chosen = lambda d: json.load(open(os.path.join(d, "result", "adapter_config.json")))
    # Both parts, attention and what follows it.
    d = folder("sees", {}, dict(lora_groups=["vision", "language", "attention", "mlp"]), bad=True)
    l, out = step_losses(d); print("  losses", l, "ms", [x["ms"] for x in only(out, "step")])
    for x in only(out, "log"): print("  ", x["text"])
    assert l[-1] < 0.7 * l[0] and "gone.png" in str(only(out, "log")) and "4 different pictures; on average one takes 32 tokens" in str(only(out, "log"))
    c = json.load(open(os.path.join(model, "config.json"))); types = c["text_config"]["layer_types"]
    words = 2 * sum(8 if t == "linear_attention" else 7 for t in types); eyes = 2 * 4 * c["vision_config"]["depth"]
    n = names(d); assert len(n) == words + eyes and sum(".visual.blocks." in x for x in n) == eyes, len(n)
    a = tensors(os.path.join(d, "result", "adapter_model.safetensors")); assert all(np.isfinite(x).all() for x in a.values())
    # The part that sees has learned: what begins at 0 is not 0 any more.
    assert all(np.abs(x).max() > 0 for k, x in a.items() if "lora_B" in k), [k for k, x in a.items() if "lora_B" in k and np.abs(x).max() == 0][:4]
    c = chosen(d); assert set(c["target_modules"]) >= {"q_proj", "in_proj_qkv", "down_proj", "qkv", "proj", "linear_fc1"} and "merger.linear_fc1" in c["exclude_modules"]
    assert os.path.exists(os.path.join(d, "result", "preprocessor_config.json"))
    # The same from the middle, to the last byte.
    f = os.path.join(d, "result", "adapter_model.safetensors"); first = open(f, "rb").read()
    assert step_losses(d, "--from", "checkpoints/3")[0] == l[3:] and open(f, "rb").read() == first
    # On with the adapter as it is: about where it ended.
    old = os.path.join(work, "sees-result"); shutil.rmtree(old, ignore_errors=True); shutil.copytree(os.path.join(d, "result"), old)
    on = step_losses(folder("sees2", dict(max_steps=1), base=old))[0]; print("  on with it", on); assert on[0] < 1.1 * l[-1]
    # One part only, and in it one kind of layers.
    for groups, has, hasnt in [(["language", "attention"], {"q_proj", "in_proj_qkv", "out_proj"}, "visual"), (["vision", "mlp"], {"linear_fc1", "linear_fc2"}, "language_model")]:
        d = folder("sees2", dict(max_steps=2), dict(lora_groups=groups)); l, _ = step_losses(d); n = names(d); c = chosen(d)
        print("  ", groups, l, len(n), "matrices"); assert n and not any(hasnt in x for x in n) and has <= set(c["target_modules"]) and "gate_proj" not in c["target_modules"]
    # Words alone, with this kind of model.
    l, _ = step_losses(folder("sees2", {}, text=True, flag=False)); print("  words alone", l); assert l[-1] < l[0]
    for how in [dict(flag=False), dict(text=True), dict(training=dict(picture_size=100)), dict(lora=dict(lora_groups=["vision"])), dict(training=dict(context=20)), dict(training=dict(method="full"))]:
        code, out = run(folder("sees2", **how)); assert code == 1 and out[-1]["type"] == "error", how; print("  ", how, out[-1]["message"])
    other = os.path.join(os.path.dirname(model), "smollm2-135m-instruct")
    if os.path.isdir(other):
        code, out = run(folder("sees2", base=other)); assert code == 1 and "cannot see" in out[-1]["message"]; print("  ", out[-1]["message"])

try:
    for p in parts:
        t = time.time(); globals()[p](); print(f"{p}: good, {time.time() - t:.0f} s", flush=True)
except Exception as e:
    print(f"{p}: {type(e).__name__} {e}\nFAIL"); sys.exit(1)
print("PASS")
