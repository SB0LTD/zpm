"""Does a GGUF file hold what a training practised? Worked out anew from the files:

    python tools/train_practise_reference.py MODEL RESULT FILE.gguf

MODEL: the folder the training began with. RESULT: an adapter, or "-" when MODEL
is itself the result of learning with all weights. FILE.gguf: its export as Q4_0
or Q8_0. The adapter is added in 32 bits, each matrix rounded as the published
layout of the two types says, and that compared with the file.

The order in which the adapter is added is not the exporter's, so a number that
lies just between two levels may fall to the other: up to one in a thousand.
"""
import json, os, struct, sys
import numpy as np

def tensors(folder, single):
    lists = os.path.join(folder, "model.safetensors.index.json")
    names = [single] if os.path.exists(os.path.join(folder, single)) else sorted(set(json.load(open(lists))["weight_map"].values()))
    o = {}
    for name in names:
        b = np.memmap(os.path.join(folder, name), np.uint8, "r"); n = int.from_bytes(bytes(b[:8]), "little")
        for k, v in json.loads(bytes(b[8:8 + n])).items():
            if k == "__metadata__": continue
            raw = b[8 + n + v["data_offsets"][0]:8 + n + v["data_offsets"][1]]
            o[k] = (raw, v["dtype"], v["shape"])
    return o
def real(t):
    raw, kind, shape = t
    if kind == "BF16": a = (raw.view(np.uint16).astype(np.uint32) << 16).view(np.float32)
    elif kind == "F16": a = raw.view(np.float16).astype(np.float32)
    else: assert kind == "F32", kind; a = np.array(raw.view(np.float32))
    return a.reshape(shape)

def boxes(path, head=False):
    """The tensors of a GGUF: name -> type, rows, columns, bytes. With `head` its keys."""
    b = np.memmap(path, np.uint8, "r"); at = 0
    def take(f):
        nonlocal at
        x = struct.unpack_from("<" + f, b, at)[0]; at += struct.calcsize(f); return x
    def text():
        nonlocal at
        n = take("Q"); at += n; return bytes(b[at - n:at]).decode("utf-8", "replace")
    def value(kind):
        if kind == 8: return text()
        if kind == 9:
            of, n = take("I"), take("Q"); return [value(of) for _ in range(n)]
        return take({0: "B", 1: "b", 2: "H", 3: "h", 4: "I", 5: "i", 6: "f", 7: "?", 10: "Q", 11: "q", 12: "d"}[kind])
    assert bytes(b[:4]) == b"GGUF"; at = 4; assert take("I") == 3
    count, pairs = take("Q"), take("Q"); keys = {}
    for _ in range(pairs):
        k = text(); keys[k] = value(take("I"))
    if head: return keys
    found = []
    for _ in range(count):
        name = text(); dims = [take("Q") for _ in range(take("I"))]; kind = take("I"); found.append((name, dims, kind, take("Q")))
    step = keys.get("general.alignment", 32); start = (at + step - 1) // step * step; o = {}
    for name, dims, kind, where in found:
        if kind not in (2, 8) or len(dims) != 2: o[name] = (kind, dims, None); continue
        size = dims[0] // 32 * {2: 18, 8: 34}[kind] * dims[1]
        o[name] = (kind, dims, b[start + where:start + where + size])
    return o

def packed(kind, x):
    """Rows to Q4_0 (2) or Q8_0 (8): 32 numbers a block, first the step in 16 bits."""
    v = x.reshape(-1, 32); far = np.abs(v).argmax(1); top = v[np.arange(len(v)), far]
    d = top / -8 if kind == 2 else np.abs(top) / 127
    by = np.where(d != 0, 1 / np.where(d != 0, d, 1), 0)[:, None].astype(np.float32); y = v * by
    if kind == 8: q = np.trunc(y + np.copysign(np.float32(0.5), y)).astype(np.int8).view(np.uint8)
    else:
        q = np.minimum(15, np.trunc(y + np.float32(8.5))).astype(np.uint8); q = q[:, :16] | q[:, 16:] << 4
    return np.concatenate([d.astype("<f2").view(np.uint8).reshape(-1, 2), q], 1)
def numbers(kind, b):
    b = np.asarray(b).reshape(-1, {2: 18, 8: 34}[kind]); d = b[:, :2].copy().view("<f2").astype(np.float32); q = b[:, 2:]
    q = q.view(np.int8).astype(np.float32) if kind == 8 else np.concatenate([q & 15, q >> 4], 1).astype(np.float32) - 8
    return q * d, np.abs(d)

parts = {"self_attn.q_proj": "attn_q", "self_attn.k_proj": "attn_k", "self_attn.v_proj": "attn_v", "self_attn.o_proj": "attn_output", "mlp.gate_proj": "ffn_gate", "mlp.up_proj": "ffn_up", "mlp.down_proj": "ffn_down"}

def check(folder, result, file, say=print):
    """The matrices compared and those that are other ones."""
    c = json.load(open(os.path.join(folder, "config.json"))); base = tensors(folder, "model.safetensors"); there = boxes(file)
    a = None
    if result != "-": a = json.load(open(os.path.join(result, "adapter_config.json"))); own = tensors(result, "adapter_model.safetensors")
    compared = wrong = same = learned = 0; left = {}
    for l in range(c["num_hidden_layers"]):
        for part, short in parts.items():
            name = f"model.layers.{l}.{part}"; w = real(base[name + ".weight"]).astype(np.float32); start = f"base_model.model.{name}."
            if a and start + "lora_A.weight" in own:
                A, B = real(own[start + "lora_A.weight"]), real(own[start + "lora_B.weight"])
                w = w + B @ A * np.float32(a["lora_alpha"] / (a["r"] ** 0.5 if a.get("use_rslora") else a["r"])); learned += 1
                if a.get("use_dora"): w = w * (real(own[start + "lora_magnitude_vector"]).reshape(-1) / np.sqrt((w.astype(np.float64) ** 2).sum(1))).astype(np.float32)[:, None]
            if c["model_type"] in ("llama", "mistral") and part[-6:] in ("q_proj", "k_proj"):
                h = c["num_attention_heads"] if part[-6] == "q" else c.get("num_key_value_heads", c["num_attention_heads"])
                w = w.reshape(h, 2, len(w) // h // 2, -1).swapaxes(1, 2).reshape(w.shape)
            kind, dims, b = there[f"blk.{l}.{short}.weight"]
            if b is None: left[kind] = left.get(kind, 0) + 1; continue
            assert dims == [w.shape[1], w.shape[0]], (name, dims, w.shape)
            want = packed(kind, w); compared += 1
            if (want == np.asarray(b).reshape(want.shape)).all(): same += 1; continue
            x, d = numbers(kind, b); y, e = numbers(kind, want); far = np.abs(x - y) / np.maximum(np.maximum(d, e), 1e-30)
            # A step in 16 bits may be the next one; 127 of them are far less than one level.
            share = float((far > 0.25).mean()); most = float(far.max()); good = share <= 1e-3 and most <= 1.6; wrong += not good
            if not good: say(f"WRONG {name}: {share:.1e} of its numbers are on another level, one by {most:.2f} steps")
    say(f"{compared} matrices compared, {learned} of them with an adapter: {same} are the same to the last bit, {wrong} are other ones")
    if left: say(f"in the file {sum(left.values())} matrices have another type (kinds {left}): they were not practised")
    return compared, wrong + sum(left.values()), learned

if __name__ == "__main__":
    compared, wrong, learned = check(*sys.argv[1:4]); good = compared > 0 and wrong == 0 and (learned > 0 or sys.argv[2] == "-")
    print("PASS" if good else "FAIL"); sys.exit(not good)
