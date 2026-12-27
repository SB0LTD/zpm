"""What does a decision model answer? Worked out anew with transformers:

    python tools/train_decide_reference.py MODEL RESULT ROWS.jsonl

MODEL: the folder the training began with. RESULT: what it wrote, an adapter or
a whole model, with additional_chat_templates/systemone.jinja. ROWS: rows of the
form `decision`, each with its question. Prints for each row the options with
their probabilities. Needs torch, transformers, safetensors and jinja2.

The text comes from the template in the result alone, rendered by jinja2, and
the model is run by transformers, so nothing here is the engine's.
"""
import json, os, sys
import torch
from jinja2.sandbox import ImmutableSandboxedEnvironment
from safetensors import safe_open
from transformers import AutoModelForCausalLM, AutoTokenizer

letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"

def options(q):
    """Key and description of each, in the order of docs/ui/TRAINING.md."""
    c = q.get("criteria")
    if q["type"] == "choice": return [(k, None) for k in c] if isinstance(c, list) else list(c.items())
    if q["type"] == "score": return [(str(i), x) for i, x in enumerate(c)]
    return [(k, (c or {}).get(k)) for k in ("true", "false")]
def place(q, answer):
    keys = [k for k, _ in options(q)]
    return keys.index({"true": "true", "false": "false"}[str(answer).lower()] if q["type"] == "noul" else str(answer))
def text(template, q):
    env = ImmutableSandboxedEnvironment(trim_blocks=True, lstrip_blocks=True); env.filters["tojson"] = lambda x: json.dumps(x, ensure_ascii=False)
    return env.from_string(template).render(type=q["type"], state=q["state"], instructions=q["instructions"], options=[dict(key=k, description=d) for k, d in options(q)])

class Answers:
    def __init__(s, model, result=None):
        """`result` may be missing for the model as it was, an adapter, or a whole model."""
        whole = result and os.path.exists(os.path.join(result, "config.json")) and not os.path.exists(os.path.join(result, "adapter_config.json"))
        folder = result if whole else model
        s.words = AutoTokenizer.from_pretrained(model)
        s.net = AutoModelForCausalLM.from_pretrained(folder, dtype=torch.float32, attn_implementation="eager").eval(); s.added = 0
        if result and not whole: s.add(result)
        s.letters = [s.words.encode(x, add_special_tokens=False) for x in letters]
        assert all(len(x) == 1 for x in s.letters); s.letters = [x[0] for x in s.letters]
    def add(s, folder):
        c = json.load(open(os.path.join(folder, "adapter_config.json"))); assert not c.get("use_dora"), "DoRA is not written down here"
        by = c["lora_alpha"] / (c["r"] ** 0.5 if c.get("use_rslora") else c["r"]); of = dict(s.net.named_modules())
        with safe_open(os.path.join(folder, "adapter_model.safetensors"), "pt") as f, torch.no_grad():
            for k in f.keys():
                if ".lora_A" not in k: continue
                name = k.removeprefix("base_model.model.").split(".lora_A")[0]
                # Without its eyes Qwen3.5 has shorter names.
                if name not in of: name = name.replace("model.language_model.", "model.", 1)
                of[name].weight += by * (f.get_tensor(k.replace(".lora_A", ".lora_B")).float() @ f.get_tensor(k).float()); s.added += 1
        assert s.added > 0, "The adapter holds no matrix that was found"
    @torch.no_grad()
    def __call__(s, template, q, temperature=1):
        ids = s.words.encode(text(template, q), add_special_tokens=False)
        out = s.net(torch.tensor([ids])).logits[0, -1].double()[s.letters[:len(options(q))]]
        return torch.softmax(out / temperature, -1).tolist()

if __name__ == "__main__":
    model, result, rows = sys.argv[1:4]
    a = Answers(model, result); template = open(os.path.join(result, "additional_chat_templates", "systemone.jinja"), encoding="utf8").read(); n = right = 0
    heat = json.load(open(os.path.join(result, "sbai-decision.json")))["temperature"]
    for x in map(json.loads, open(rows, encoding="utf8")):
        p = a(template, x, heat[x["type"]]); n += 1; right += p.index(max(p)) == place(x, x["answer"])
        print({k: round(v, 4) for (k, _), v in zip(options(x), p)}, "right:", x["answer"])
    assert n > 0, "No rows were read"
    print(f"{right} of {n} are right")
