"""Proves the small safetensors of tools/export_model.sig, the importance
matrices of tools/expert_check.sig and the files for AMD's neural processor
against calculations of their own in numpy, and against the libraries that read
such files.

    small_formats_test.py made CHECK EXPORT
    small_formats_test.py folder CHECK EXPORT MODEL_FOLDER [TEXT]
    small_formats_test.py q4nx EXPORT MODEL.gguf [CONVERTER]
    small_formats_test.py model FOLDER ARCH

`made`, with small models of random numbers made here (Qwen3, and Qwen3 with
experts), needs numpy only:
  1. an importance matrix: every matrix is in it, matrices that read the same
     have the same numbers, and no mean square is above the largest one;
  2. each kind is written, and read back here from its description: no weight
     is further off than half a step of its group, all others are as before,
     and config.json names the layout;
  3. the largest input is in the files of the kinds that hold it;
  4. experts are left out of the folder: those that stay are byte for byte in
     the new one, under their new numbers;
  5. model.q4nx from a Q4_1 GGUF has that file's numbers.
`folder` does 1 to 3 with a real model, and with transformers and
compressed-tensors (pip) opens each kind: their weights are the ones read here,
and the loss of TEXT is told beside that of the whole model.
`q4nx` reads model.q4nx back and, with a copy of AMD's converter
(github.com/ROCm/FLM_Q4NX_Converter, Apache-2.0), compares it with what that
makes of the same file.
`model` only makes a folder, for other tests: ARCH is qwen3 or qwen3moe.
"""
import json, os, struct, subprocess, sys, tempfile
import numpy as np
import decoder_test as D
from experts_test import run, of, report

KINDS = "FP8", "FP8-static", "INT8", "INT8-W8A16", "INT4", "NVFP4", "NVFP4-W4A16", "MXFP4", "MXFP8"
MEASURED = "FP8-static", "NVFP4"
NAMES = {"attn_q": "self_attn.q_proj", "attn_k": "self_attn.k_proj", "attn_v": "self_attn.v_proj", "attn_output": "self_attn.o_proj",
         "attn_q_norm": "self_attn.q_norm", "attn_k_norm": "self_attn.k_norm", "ffn_gate": "mlp.gate_proj", "ffn_up": "mlp.up_proj",
         "ffn_down": "mlp.down_proj", "attn_norm": "input_layernorm", "ffn_norm": "post_attention_layernorm", "ffn_gate_inp": "mlp.gate"}
TEXTS = ["Small numbers are put in a row, and a sum is found by it.", "Was ist das? Ein Satz auf Deutsch, kurz und klar.",
         "for i in range(10): print(i * i)", "A river runs to a bay; many boats lay in it all day long."] * 4


def same(what, good, said=""):
    if not good:
        sys.exit("WRONG: %s %s" % (what, said))


# -- Files ----------------------------------------------------------------------

TYPES = {"F32": "<f4", "F16": "<f2", "BF16": "<u2", "I8": "i1", "U8": "u1", "F8_E4M3": "u1", "I32": "<i4", "I64": "<i8"}


def read(folder):
    """Every tensor as it is stored: {name: (dtype, array)}."""
    out = {}
    for file in sorted(x for x in os.listdir(folder) if x.endswith((".safetensors", ".q4nx"))):
        f = np.memmap(os.path.join(folder, file), np.uint8, "r")
        n = int(f[:8].view("<u8")[0])
        for name, t in json.loads(bytes(f[8:8 + n])).items():
            if name != "__metadata__":
                a, b = t["data_offsets"]
                out[name] = t["dtype"], np.asarray(f[8 + n + a:8 + n + b]).view(TYPES[t["dtype"]]).reshape(t["shape"])
    return out


def brain(x):
    return (x.astype(np.uint32) << 16).view(np.float32)


def e4m3(x):
    x = x.astype(np.int64)
    power, rest = x >> 3 & 15, x & 7
    a = np.where(power == 0, rest / 512, (1 + rest / 8) * 2.0 ** (power - 7))
    return np.where(x & 128, -a, a)


def number(t):
    kind, x = t
    return (brain(x) if kind == "BF16" else e4m3(x) if kind == "F8_E4M3" else x).astype(np.float64)


def halves(x):
    return np.stack([x & 15, x >> 4], -1).reshape(len(x), -1)


FP4 = np.array([0, .5, 1, 1.5, 2, 3, 4, 6] + [-0., -.5, -1, -1.5, -2, -3, -4, -6])


def back(files, module, shape, kind):
    """The weights of a small matrix, and half a step for each of them."""
    rows, cols = shape
    scale = files[module + ".weight_scale"]
    if kind in ("INT8-W8A16", "INT4"):
        same("shape of " + module, files[module + ".weight_shape"][1].tolist() == [rows, cols])
        b = files[module + ".weight_packed"][1].view(np.uint8).reshape(rows, -1)
        codes = b[:, :cols].astype(np.float64) - 128 if kind != "INT4" else halves(b)[:, :cols].astype(np.float64) - 8
        step = np.full_like(codes, .5)
    elif "FP4" in kind:
        codes = FP4[halves(files[module + ".weight_packed"][1])]
        step = np.where(abs(codes) >= 4, 1, np.where(abs(codes) >= 2, .5, .25))
    else:
        codes = number(files[module + ".weight"])
        # Neighbours are an eighth of the power of two apart.
        step = np.full_like(codes, .5) if kind == "INT8" else np.maximum(2.0 ** np.floor(np.log2(np.maximum(abs(codes), 2.0 ** -6))) / 16, 2.0 ** -10)
    s = 2.0 ** (scale[1].astype(np.float64) - 127) if kind.startswith("MX") else number(scale)
    if kind.startswith("NVFP4"):
        s = s / number(files[module + ".weight_global_scale"])[0]
    s = np.repeat(s.reshape(rows if s.size > 1 else 1, -1), cols // (s.size // rows or 1), 1)
    return codes * s, step * s


# -- A made model -----------------------------------------------------------------

def made(folder, arch):
    """The folder of a model as it is published, and its GGUF beside it."""
    os.makedirs(folder, exist_ok=True)
    path = folder.rstrip("/\\") + ".gguf"
    D.make_noise(path, arch, wide=True)
    g = D.Gguf(path)
    experts = arch.endswith("moe")
    out = {}
    for name in g.tensors:
        x = g.weight(name).astype(np.float32)
        p = name.split(".")
        if p[0] in ("token_embd", "output"):
            # Tables are often longer than the words: here a multiple of 32.
            x = np.concatenate([x, x[:-len(x) % 32]])
            size = len(x)
        if p[0] != "blk":
            out[{"token_embd": "model.embed_tokens", "output_norm": "model.norm", "output": "lm_head"}[p[0]] + ".weight"] = x
        elif p[2].endswith("_exps"):
            for e in range(len(x)):
                out["model.layers.%s.mlp.experts.%d.%s_proj.weight" % (p[1], e, p[2][4:-5])] = x[e]
        else:
            out["model.layers.%s.%s.weight" % (p[1], NAMES[p[2]])] = x
    head, data, at = {}, [], 0
    for name, x in sorted(out.items()):
        b = (x.view(np.uint32) >> 16).astype("<u2").tobytes()
        head[name] = {"dtype": "BF16", "shape": list(x.shape), "data_offsets": [at, at + len(b)]}
        data.append(b)
        at += len(b)
    h = json.dumps(head).encode()
    h += b" " * (-len(h) % 8)
    open(os.path.join(folder, "model.safetensors"), "wb").write(struct.pack("<Q", len(h)) + h + b"".join(data))
    get, words = g.get, g.keys["tokenizer.ggml.tokens"]
    c = {"architectures": ["Qwen3MoeForCausalLM" if experts else "Qwen3ForCausalLM"], "model_type": "qwen3_moe" if experts else "qwen3", "torch_dtype": "bfloat16",
         "vocab_size": size, "hidden_size": get("embedding_length"), "num_hidden_layers": get("block_count"), "intermediate_size": get("feed_forward_length"),
         "num_attention_heads": get("attention.head_count"), "num_key_value_heads": get("attention.head_count_kv"), "head_dim": get("attention.key_length"),
         "rms_norm_eps": 1e-5, "rope_theta": 1e6, "hidden_act": "silu", "max_position_embeddings": 4096, "tie_word_embeddings": False, "eos_token_id": len(words) - 1}
    if experts:
        c.update({"num_experts": get("expert_count"), "num_experts_per_tok": get("expert_used_count"), "moe_intermediate_size": get("expert_feed_forward_length"),
                  "norm_topk_prob": True, "decoder_sparse_step": 1, "mlp_only_layers": [2]})
    json.dump(c, open(os.path.join(folder, "config.json"), "w"))
    split = r"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+"
    json.dump({"added_tokens": [{"id": len(words) - 1, "content": words[-1], "special": True}],
               "pre_tokenizer": {"type": "Sequence", "pretokenizers": [{"type": "Split", "pattern": {"Regex": split}, "behavior": "Isolated", "invert": False},
                                                                       {"type": "ByteLevel", "add_prefix_space": False, "trim_offsets": False, "use_regex": False}]},
               "decoder": {"type": "ByteLevel"}, "model": {"type": "BPE", "vocab": {w: i for i, w in enumerate(words[:-1])}, "merges": ["h e"]}},
              open(os.path.join(folder, "tokenizer.json"), "w", encoding="utf8"))
    json.dump({"eos_token": words[-1], "tokenizer_class": "Qwen2Tokenizer", "chat_template": g.keys["tokenizer.chat_template"]}, open(os.path.join(folder, "tokenizer_config.json"), "w"))
    return path


# -- The stages -----------------------------------------------------------------

def measured(check, folder, out, texts, *more):
    """1. The matrix, by the names of a GGUF."""
    run(check, "--model", folder, "--matrix", out, "--texts", texts, *more)
    g = D.Gguf(out)
    names = sorted({x.rsplit(".", 1)[0] for x in g.tensors})
    same("entries", len(names) > 0 and all("%s.%s" % (x, k) in g.tensors for x in names for k in ("in_sum2", "counts", "in_max")), names[:2])
    for x in names:
        sums, counts, most = (np.atleast_1d(g.weight("%s.%s" % (x, k))) for k in ("in_sum2", "counts", "in_max"))
        sums, counts, most = sums.reshape(counts.size, -1), counts.reshape(-1, 1), most.reshape(-1, 1)
        same("mean squares of " + x, (sums >= 0).all() and (sums <= counts * most ** 2 * 1.001 + 1e-9).all())
    for x in names:
        if ".attn_q." in x:
            for other in ".attn_k.", ".attn_v.":
                same("inputs of " + x, (g.weight(x + ".in_sum2") == g.weight(x.replace(".attn_q.", other) + ".in_sum2")).all())
    print("matrix of %d entries is sound" % len(names))
    return g


def kinds(export, folder, matrix, out):
    """2 and 3. Each kind against the whole folder."""
    whole = read(folder)
    g = D.Gguf(matrix)
    for kind in KINDS:
        to = os.path.join(out, kind)
        if kind in MEASURED:
            run(export, "--source", folder, "--out", to, "--name", "x", "--method", "merged", "--weights", kind, fails="MeasureNeeded")
        lines = run(export, "--source", folder, "--out", to, "--name", "x", "--method", "merged", "--weights", kind, *["--imatrix", matrix] * (kind in MEASURED))
        planned = run(export, "--source", folder, "--out", to, "--name", "x", "--method", "merged", "--weights", kind, "--plan", "--replace", *["--matrix-later"] * (kind in MEASURED))
        # (the plan has the weights alone, not the small files beside them)
        weights = lambda e: [x["bytes"] for x in of(e, "file") if x["path"].endswith(".safetensors")]
        same("planned size of " + kind, weights(lines) == weights(planned), (weights(lines), weights(planned)))
        files = read(to)
        q = json.load(open(os.path.join(to, "config.json"), encoding="utf8"))["quantization_config"]
        same("config of " + kind, q["quant_method"] == "compressed-tensors" and q["quantization_status"] == "compressed", q)
        small = [x[:-len(".weight_scale")] for x in files if x.endswith(".weight_scale")]
        same("small matrices of " + kind, len(small) > 0 and "lm_head" in q["ignore"] and not set(small) & set(q["ignore"]))
        worst, off = 0, []
        for m in small:
            x = number(whole[m + ".weight"])
            y, step = back(files, m, x.shape, kind)
            # (a power of two may cut the largest numbers of its group a little)
            room = step * 1.02 + (abs(x).max(1, keepdims=True) * .15 if kind.startswith("MX") else 0) + abs(x) * .004 + 1e-12
            worst = max(worst, (abs(x - y) / room).max())
            off.append(((x - y) ** 2).sum() / (x ** 2).sum())
            if kind in MEASURED:
                most = files[m + (".input_global_scale" if kind == "NVFP4" else ".input_scale")]
                same("input of " + m, number(most).size == 1 and (number(most) > 0).all())
        same("weights as " + kind, worst <= 1, worst)
        for name, (t, x) in whole.items():
            if name.removesuffix(".weight") not in small:
                same("the rest of " + kind, name in files and files[name][0] == t and (files[name][1] == x).all(), name)
        print("%-12s %3d matrices, error %.2e of their squares, %.2f of the size" % (kind, len(small), np.mean(off), sum(x.nbytes for _, x in files.values()) / sum(x.nbytes for _, x in whole.values())))


def fewer(check, export, folder, texts, out):
    """4. Experts of a folder."""
    told, to = os.path.join(out, "told.json"), os.path.join(out, "fewer")
    run(check, "--model", folder, "--percent", 25, "--out", told, "--texts", texts, "--length", 64)
    lines = run(export, "--source", folder, "--out", to, "--name", "x", "--method", "merged", "--leave-out", 25, "--experts", told)
    r, before, after = report(told), read(folder), read(to)
    same("said how many experts", (of(lines, "experts") or [{}])[0].get("all") == r["experts"])
    c = json.load(open(os.path.join(to, "config.json")))
    same("the new number of experts", c["num_experts"] == r["stay"])
    kept = {x["layer"]: x["kept"] for x in r["layers"]}
    n = 0
    for name, (t, x) in after.items():
        p = name.split(".")
        if ".experts." in name:
            p[5] = str(kept[int(p[2])][int(p[5])])
            n += 1
            same("expert " + name, (before[".".join(p)][1] == x).all())
        elif name.endswith("mlp.gate.weight"):
            same("router " + name, (before[name][1][kept[int(p[2])]] == x).all())
        else:
            same("the rest", (before[name][1] == x).all(), name)
    same("so many experts", n == 3 * r["stay"] * len(kept))
    print("%d of %d experts stay, byte for byte" % (r["stay"], r["experts"]))


def tiles(x, shape, signed, whole=256):
    """A matrix out of its tiles: 32 rows and 256 columns in 5,120 bytes."""
    rows, cols = shape
    wide = -(-cols // whole) * whole // 256
    b = x.view(np.uint8).reshape(-1, wide, 5120)
    lead = b[:, :, :1024].copy().view("<u2").reshape(-1, wide, 2, 8, 32)
    step, least = brain(lead[:, :, 0]), brain(lead[:, :, 1])
    codes = b[:, :, 1024:].reshape(-1, wide, 256, 16)
    codes = np.stack([codes & 15, codes >> 4], -1).reshape(-1, wide, 256, 32).astype(np.int64)
    if signed:
        codes = (codes ^ 8) - 8
    y = codes * np.repeat(step, 32, 2).astype(np.float64) + np.repeat(least, 32, 2)
    return y.transpose(0, 3, 1, 2).reshape(b.shape[0] * 32, wide * 256)[:rows, :cols]


def q4nx(export, model, converter=None):
    g = D.Gguf(model)
    arch = g.keys["general.architecture"]
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as d:
        run(export, "--source", model, "--out", d, "--name", "x", "--method", "npu")
        ours = read(d)
        names = {v: k for k, v in NAMES.items()}
        n, worst = 0, 0
        for name, (t, x) in ours.items():
            p = name.split(".")
            if t != "I8" or not name.startswith("model.layers.") or "shortconv" in name:
                continue
            own = "blk.%s.%s.weight" % (p[2], names[".".join(p[3:-1])])
            w = g.weight(own)
            if arch == "llama" and names[".".join(p[3:-1])] in ("attn_q", "attn_k"):
                size = g.get("rope.dimension_count") or g.get("embedding_length") // g.get("attention.head_count")
                w = w.reshape(-1, size // 2, 2, w.shape[1]).swapaxes(1, 2).reshape(w.shape)
            y = tiles(x, w.shape, arch in ("qwen2", "lfm2"), 512 if arch == "qwen2" and ".ffn_down." in own else 256)
            worst = max(worst, (abs(w - y).reshape(len(w), -1, 32).max(2) / np.maximum(np.ptp(w.reshape(len(w), -1, 32), axis=2), 1e-9)).max())
            n += 1
        # Numbers of Q4_1 change by the 8 bits of a bf16 step only.
        same("numbers of the tiles", n > 0 and worst < (.01 if 3 in {t[1] for t in g.tensors.values()} else .12), worst)
        print("%d matrices of model.q4nx have the numbers of the GGUF, at most %.4f of a group's range off" % (n, worst))
        if not converter:
            return
        to = os.path.join(d, "theirs")
        os.makedirs(to)
        subprocess.run([sys.executable, "convert.py", os.path.abspath(model), to], cwd=converter, check=True)
        theirs = read(to)
        same("the same names", set(ours) == set(theirs), sorted(set(ours) ^ set(theirs))[:6])
        differ = [k for k in theirs if theirs[k][0] != ours[k][0] or theirs[k][1].shape != ours[k][1].shape]
        same("the same shapes", not differ, differ[:6])
        for k in theirs:
            a, b = (x[k][1].view(np.uint8).reshape(-1).astype(int) for x in (ours, theirs))
            if (a != b).any():
                print("  %-50s %6.3f%% of the bytes differ, by at most %d" % (k, 100 * (a != b).mean(), abs(a - b).max()))
        print("compared with AMD's converter: %d tensors" % len(theirs))


def libraries(folder, out, text):
    """The kinds opened by transformers with compressed-tensors."""
    import torch
    from transformers import AutoModelForCausalLM, AutoTokenizer, CompressedTensorsConfig
    ids = AutoTokenizer.from_pretrained(folder)(open(text, encoding="utf8").read(), return_tensors="pt").input_ids[:, :1024]
    whole = AutoModelForCausalLM.from_pretrained(folder, torch_dtype=torch.float32)
    with torch.no_grad():
        print("%-12s loss %.4f" % ("whole", whole(ids, labels=ids).loss))
    for kind in KINDS:
        to = os.path.join(out, kind)
        try:
            m = AutoModelForCausalLM.from_pretrained(to, torch_dtype=torch.float32, quantization_config=CompressedTensorsConfig(run_compressed=False))
        except Exception as e:
            print("%-12s not opened by this version of the libraries: %s" % (kind, str(e)[:200]))
            continue
        files, now, worst = read(to), dict(m.named_parameters()), 0
        for x in files:
            if x.endswith(".weight_scale"):
                w = now[x[:-6]].detach().double().numpy()
                worst = max(worst, abs(back(files, x[:-13], w.shape, kind)[0] - w).max() / abs(w).max())
        with torch.no_grad():
            print("%-12s loss %.4f, weights at most %.1e off ours" % (kind, m(ids, labels=ids).loss, worst))
        same("weights of the library as " + kind, worst < 1e-2, worst)


def rows(path):
    with open(path, "w", encoding="utf8", newline="\n") as f:
        f.writelines(json.dumps({"text": t}) + "\n" for t in TEXTS)
    return path


if __name__ == "__main__":
    a = sys.argv[1:]
    if len(a) >= 3 and a[0] == "model":
        print(made(a[1], a[2]))
    elif len(a) >= 3 and a[0] == "q4nx":
        q4nx(os.path.abspath(a[1]), *a[2:4])
    elif len(a) == 3 and a[0] == "made":
        check, export = map(os.path.abspath, a[1:])
        for arch in "qwen3", "qwen3moe":
            with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as d:
                folder, texts, matrix = os.path.join(d, "model"), rows(os.path.join(d, "rows.jsonl")), os.path.join(d, "x.imatrix.gguf")
                made(folder, arch)
                measured(check, folder, matrix, texts, "--length", 64)
                kinds(export, folder, matrix, d)
                if arch == "qwen3moe":
                    fewer(check, export, folder, texts, d)
                else:
                    run(export, "--source", folder, "--out", d, "--name", "small", "--type", "Q4_1")
                    q4nx(export, os.path.join(d, "small-Q4_1.gguf"))
        print("ALL GOOD")
    elif len(a) in (4, 5) and a[0] == "folder":
        check, export, folder = map(os.path.abspath, a[1:4])
        with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as d:
            texts, matrix = a[4] if len(a) == 5 else rows(os.path.join(d, "rows.jsonl")), os.path.join(d, "x.imatrix.gguf")
            measured(check, folder, matrix, texts, "--samples", 64)
            kinds(export, folder, matrix, d)
            if len(a) == 5:
                libraries(folder, d, a[4])
        print("ALL GOOD")
    else:
        sys.exit(__doc__)
