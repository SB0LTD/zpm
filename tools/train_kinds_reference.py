"""The kinds of models the training engine teaches, against transformers and torch:

    python train_kinds_reference.py sbai-train.exe TOKENIZER_FOLDER WORK_FOLDER [--card | --processor] [kind]

TOKENIZER_FOLDER: any folder with the tokenizer of a Llama or Qwen model, such as
SmolLM2-135M-Instruct; its weights are not read. For each kind a very small model with random
weights is made by transformers. The engine and torch then teach it four steps, once all weights
and once adapters that start alike; every loss must agree, and with the adapters also what they
became. A gradient that is wrong anywhere, the router's and the experts' among them, shows in the
second loss.

Kinds: mixtral, qwen3_moe, granite, granitemoe, phi3, phi3_long, gemma2, gemma3_text: with
transformers 4.57 (from 5 on it joins the experts under other names). qwen3_5 (vectors: questions
and the texts that belong to them; adapters only): with transformers from 5.3.
Needs torch, transformers, safetensors; no card, no network. Ends with PASS or FAIL.
"""
import copy, json, os, re, shutil, subprocess, sys
import torch
import torch.nn.functional as F
import transformers
from safetensors.torch import load_file
from transformers import AutoConfig, AutoModelForCausalLM

exe, words, work = map(os.path.abspath, sys.argv[1:4])
card = "--card" in sys.argv
device = ["--device", "card" if card else "processor"] if card or "--processor" in sys.argv else []
new = int(transformers.__version__.split(".")[0]) >= 5
vocab = json.load(open(os.path.join(words, "tokenizer.json"), encoding="utf8"))["model"]["vocab"]
said = ["The", " capital", " of", " France", " is", " Paris", ".", " It", " is", " a", " big", " city"]
own = json.load(open(os.path.join(words, "tokenizer_config.json"), encoding="utf8"))
STEPS, RATE, RANK, ALPHA = 4, 2e-3, 8, 16

small = dict(vocab_size=1 + max([*vocab.values()] + [int(k) for k in own.get("added_tokens_decoder", {})]), hidden_size=64, intermediate_size=96, num_hidden_layers=3, num_attention_heads=4,
             num_key_value_heads=2, max_position_embeddings=128, rms_norm_eps=1e-6, attention_dropout=0.0, pad_token_id=None, bos_token_id=1, eos_token_id=2)
gains = dict(embedding_multiplier=6.0, residual_multiplier=0.4, attention_multiplier=0.1, logits_scaling=3.0)
kinds = {
    "mixtral": dict(num_local_experts=4, num_experts_per_tok=2, sliding_window=None),
    "qwen3_moe": dict(num_experts=6, num_experts_per_tok=2, moe_intermediate_size=64, norm_topk_prob=True, decoder_sparse_step=1, head_dim=16),
    "granite": gains,
    "granitemoe": gains | dict(num_local_experts=4, num_experts_per_tok=2),
    "phi3": dict(sliding_window=None),
    # (transformers takes the long factors as soon as a text is longer than 8, the engine when the run's context is)
    "phi3_long": dict(sliding_window=None, original_max_position_embeddings=8, rope_scaling=dict(type="longrope", short_factor=[1.0] * 8, long_factor=[1.0, 1.2, 1.5, 2.0, 3.0, 4.0, 6.0, 8.0])),
    "gemma2": dict(head_dim=16, query_pre_attn_scalar=16, sliding_window=5, attn_logit_softcapping=2.0, final_logit_softcapping=3.0),
    "gemma3_text": dict(head_dim=16, query_pre_attn_scalar=16, sliding_window=5, num_hidden_layers=7),
    "qwen3_5": dict(num_hidden_layers=4, head_dim=16, linear_num_key_heads=2, linear_key_head_dim=8, linear_num_value_heads=4, linear_value_head_dim=16, linear_conv_kernel_dim=4),
}

def folder_of(kind):
    d = os.path.join(work, "model-" + kind); shutil.rmtree(d, True); os.makedirs(d)
    torch.manual_seed(7)
    name = kind.removesuffix("_long") + ("_text" if kind == "qwen3_5" else "")
    m = AutoModelForCausalLM.from_config(AutoConfig.for_model(name, **small | kinds[kind]), attn_implementation="eager").float().eval()
    # Weights large enough for every bend and bound to matter.
    with torch.no_grad():
        for k, p in m.named_parameters():
            # (and a router sure enough that rounding does not choose another expert)
            if p.dim() > 1: p.mul_(30 if ".gate." in k or ".router." in k else 6 if "embed" not in k else 1)
    m.save_pretrained(d, safe_serialization=True)
    for f in os.listdir(words):
        if f.endswith((".json", ".jinja")) and f not in ("config.json", "generation_config.json") and not f.endswith("index.json"): shutil.copy(os.path.join(words, f), d)
    return d, m.double()

def train(name, base, rows, form, **training):
    d = os.path.join(work, name); shutil.rmtree(d, True); os.makedirs(d)
    t = dict(limit="steps", max_steps=STEPS, context=64, learning_rate=RATE, batch_size=len(rows), accumulation=1, warmup_steps=0, schedule="constant", optimizer="adamw", weight_decay=0, beta1=0.9, beta2=0.999, max_gradient=0, packing=False, keep_checkpoints=0) | training
    json.dump(dict(format="sbai-training", version=1, name="", model=dict(id=base, local=True, gguf=False, adapter=False), dataset=dict(form=form), training=t,
                   lora=dict(lora_rank=RANK, lora_alpha=ALPHA, lora_dropout=0), logging=dict(log_every=1)), open(os.path.join(d, "config.json"), "w"))
    open(os.path.join(d, "rows.jsonl"), "w").write("".join(json.dumps(x) + "\n" for x in rows))
    # (its input stays open: the end of it means that the studio is gone, and stops the run)
    p = subprocess.Popen([exe, "--run", d, *device], stdin=subprocess.PIPE, stdout=subprocess.PIPE, cwd=d)
    p.stdin.write(b'{"type":"go"}\n'); p.stdin.flush()
    out = [json.loads(x) for x in p.stdout]
    p.wait()
    assert p.returncode == 0, out[-1] if out else "the engine said nothing"
    return [x["loss"] for x in out if x["type"] == "step"], os.path.join(d, "result")

def tokens(list_): return [vocab[t.replace(" ", "\u0120")] for t in list_]
begins = [1] if own.get("add_bos_token") else []

def place(weights, module):
    """The weight an adapter belongs to, and its rows."""
    e = re.fullmatch(r"(.*\.block_sparse_moe)\.experts\.(\d+)\.(gate|up|down)", module)
    if e is None: return module + ".weight", None
    way = "output_linear" if e[3] == "down" else "input_linear"; w = weights[f"{e[1]}.{way}.weight"]; n = int(e[2])
    return f"{e[1]}.{way}.weight", (n, slice(None) if e[3] == "down" else slice(0, w.shape[1] // 2) if e[3] == "gate" else slice(w.shape[1] // 2, None))

first = {}
def follow(m, loss, learned, weights_of, note=True):
    o = torch.optim.AdamW(learned, lr=RATE, betas=(0.9, 0.999), eps=1e-8, weight_decay=0); got = []
    for _ in range(STEPS):
        o.zero_grad(); l = loss(lambda ids: torch.func.functional_call(m, weights_of(), (torch.tensor([ids]),), dict(use_cache=False, output_hidden_states=True))); l.backward()
        # An expert that no word came to has a gradient of nothing here, not none: what it learned before goes on, as in the engine.
        for x in learned: x.grad = torch.zeros_like(x) if x.grad is None else x.grad
        if note and not got: first.update({id(x): x.grad.detach().abs() for x in learned})
        o.step(); got.append(l.item())
    return got

def close(what, a, b, first, later):
    print(f"  {what}: engine", [round(x, 5) for x in a], "torch", [round(x, 5) for x in b])
    assert len(a) == len(b) == STEPS and abs(a[0] - b[0]) < first and all(abs(x - y) < later * max(1, abs(y)) for x, y in zip(a[1:], b[1:])), what

def check(kind):
    base, m = folder_of(kind); start = {k: v.detach().clone() for k, v in m.state_dict().items()}
    vectors = kind == "qwen3_5"
    if vectors:
        parts = [(said[:4], said[7:10]), (said[7:12], said[4:6])]
        rows, form = [dict(anchor="".join(a), positive="".join(b)) for a, b in parts], "pairs"
        def loss(read):
            def vector(t): return F.normalize(read(begins + tokens(t)).hidden_states[-1][0, -1], dim=-1)
            s = 20 * torch.stack([vector(a) for a, _ in parts]) @ torch.stack([vector(b) for _, b in parts]).T
            return F.cross_entropy(s, torch.arange(len(parts)))
    else:
        rows, form = [dict(text="".join(said))], "text"
        ids = begins + tokens(said) + [small["eos_token_id"]]
        def loss(read): y = read(ids).logits[0]; return F.cross_entropy(y[:-1].double(), torch.tensor(ids[1:]))
    how = "vectors" if vectors else kind
    if not vectors:
        got, _ = train(how + "-full", base, rows, form, method="full")
        want = follow(m, loss, list(m.parameters()), lambda: dict(m.named_parameters()))
        close("all weights", got, want, 0.02 if card else 5e-4, 0.03 if card else 5e-3)
    # The adapters as they begin: what a run without steps of any size leaves.
    _, begin = train(how + "-begin", base, rows, form, method="lora", learning_rate=0, max_steps=1)
    a = load_file(os.path.join(begin, "adapter_model.safetensors"))
    got, end = train(how + "-lora", base, rows, form, method="lora")
    pairs = {}
    for k, v in a.items():
        x = re.fullmatch(r"base_model\.model\.(.*)\.lora_([AB])\.weight", k); assert x, k
        pairs.setdefault(x[1], {})[x[2]] = v.double().clone().requires_grad_()
    if kind in ("mixtral", "qwen3_moe", "granitemoe"): assert any(".experts." in k for k in pairs), "no adapters on experts"
    def changed():
        w = dict(start); done = {}
        if m.config.tie_word_embeddings: w.pop("lm_head.weight", None)
        for module, p in pairs.items():
            name, rows_ = place(start, module); add = ALPHA / RANK * p["B"] @ p["A"]
            if rows_ is None: w[name] = start[name] + add
            else: done.setdefault(name, []).append((rows_, add))
        for name, list_ in done.items():
            t = torch.zeros_like(start[name])
            for at, add in list_: t = t.index_put((torch.tensor(at[0]),), F.pad(add, (0, 0, at[1].start or 0, t.shape[1] - (at[1].stop or t.shape[1]))), accumulate=True)
            w[name] = start[name] + t
        return w
    if card and not vectors:
        # The card counts in fewer digits, and near a tie a word then goes to another expert. How much that alone changes:
        # torch learns the same once more with rounded weights.
        exact, low = pairs, copy.deepcopy(m).to(torch.bfloat16); pairs = {k: {q: v.detach().clone().requires_grad_() for q, v in p.items()} for k, p in exact.items()}
        def loss_low(read): y = read(ids).logits[0]; return F.cross_entropy(y[:-1].double(), torch.tensor(ids[1:]))
        follow(low, loss_low, [x for p in pairs.values() for x in p.values()], lambda: {k: v.to(torch.bfloat16) for k, v in changed().items()}, False)
        rounded, pairs = pairs, exact
    want = follow(m, loss, [x for p in pairs.values() for x in p.values()], changed)
    close("adapters", got, want, 0.02 if card else 5e-4, 0.03 if card else 5e-3)
    b = load_file(os.path.join(end, "adapter_model.safetensors")); off, low_off = [], []
    for module, p in pairs.items():
        x, y = b[f"base_model.model.{module}.lora_B.weight"].double(), p["B"].detach()
        # (AdamW takes a full step along a gradient that is nothing but rounding: those numbers say nothing)
        g = first[id(p["B"])]; firm = g > 1e-4 * g.mean(); x, y = x * firm, y * firm
        if y.norm() > 0:
            off.append(((x - y).norm() / y.norm()).item())
            if card and not vectors: low_off.append(((rounded[module]["B"].detach() * firm - y).norm() / y.norm()).item())
    worst, middle = max(off), sorted(off)[len(off) // 2]; print(f"  what the adapters became differs by {100 * worst:.2f}% at most, {100 * middle:.2f}% in the middle", end="")
    if low_off: print(f"; torch with rounded weights: {100 * max(low_off):.2f}%, {100 * sorted(low_off)[len(low_off) // 2]:.2f}%", end="")
    print(); assert worst < max([0.25 if card else 0.05] + low_off) and middle < (0.15 if card else 0.05)

asked = [x for x in sys.argv[4:] if x[0] != "-"] or [k for k in kinds if (k == "qwen3_5") == new]
os.makedirs(work, exist_ok=True)
bad = 0
for kind in asked:
    assert (kind == "qwen3_5") == new, f"{kind} needs another version of transformers than {transformers.__version__}"
    print(kind)
    try: check(kind)
    except AssertionError as e: bad += 1; print("  FAIL", e)
print("FAIL" if bad else "PASS"); sys.exit(bad > 0)
