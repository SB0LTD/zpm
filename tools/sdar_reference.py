"""Do our rounds of a diffusion model (SDAR) agree with transformers?

    python tools/sdar_reference.py tiny FOLDER
    python tools/sdar_reference.py compare CHECK FOLDER [--block N] [--rounds N]
        [--sure X] [--count N] [--say TEXT] [-- more of CHECK's arguments]

`tiny` writes a small model of random numbers to FOLDER, which must be new, in
the files of JetLM/SDAR-1.7B-Chat-b32: a config.json that says "sdar", weights
in safetensors, and a token for a blank that only tokenizer_config.json names.
`compare` has CHECK (src/decoder/check.sig) read the folder and write some
blocks, and does the same with transformers: its own Qwen3, whose layers SDAR
has, with a mask that lets a token see its whole block. No code out of the
folder is run. Needs torch, transformers 4.53 or later and safetensors.

The rounds follow the makers' generate.py: a block of blanks, a token and its
probability for each, all above SURE stay, or the best ones when these are too
few, and what stays is never changed.
"""
import argparse, json, os, subprocess, sys, tempfile
import numpy as np
import torch
from safetensors import safe_open
from safetensors.torch import save_file
from transformers import AutoTokenizer, Qwen3Config, Qwen3ForCausalLM

SPLIT = r"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+"
SKIPPED = ("architectures", "auto_map", "model_type", "transformers_version", "torch_dtype", "dtype", "fuse_cross_entropy", "_name_or_path")


def tiny(folder):
    os.makedirs(folder)
    write = lambda name, x: open(os.path.join(folder, name), "w", encoding="utf8", newline="\n").write(x if isinstance(x, str) else json.dumps(x, ensure_ascii=False, indent=1))
    config = dict(architectures=["SDARForCausalLM"], model_type="sdar", attention_bias=False, attention_dropout=0.0, bos_token_id=257, eos_token_id=257,
                  head_dim=32, hidden_act="silu", hidden_size=128, intermediate_size=192, max_position_embeddings=4096, max_window_layers=5, num_attention_heads=4,
                  num_hidden_layers=5, num_key_value_heads=2, rms_norm_eps=1e-6, rope_scaling=None, rope_theta=1000000, sliding_window=None,
                  tie_word_embeddings=False, torch_dtype="bfloat16", use_cache=True, use_sliding_window=False, vocab_size=272)
    write("config.json", config)
    # The bytes, a pair, and the added tokens.
    spare = iter(range(256, 512))
    chars = [chr(b) if 33 <= b <= 126 or 161 <= b <= 172 or b >= 174 else chr(next(spare)) for b in range(256)]
    added = lambda word, special: dict(content=word, lstrip=False, normalized=False, rstrip=False, single_word=False, special=special)
    old = {257: added("<|endoftext|>", True), 258: added("<|im_start|>", True), 259: added("<|im_end|>", True)}
    new = {260: added("<think>", False), 261: added("</think>", False), 262: added("<|MASK|>", False)}
    level = dict(type="ByteLevel", add_prefix_space=False, trim_offsets=False, use_regex=False)
    write("tokenizer.json", dict(version="1.0", truncation=None, padding=None, added_tokens=[dict(id=i, **t) for i, t in old.items()], normalizer=dict(type="NFC"),
          pre_tokenizer=dict(type="Sequence", pretokenizers=[dict(type="Split", pattern=dict(Regex=SPLIT), behavior="Isolated", invert=False), level]), post_processor=level, decoder=level,
          model=dict(type="BPE", dropout=None, unk_token=None, continuing_subword_prefix="", end_of_word_suffix="", fuse_unk=False, byte_fallback=False,
                     vocab={**{c: i for i, c in enumerate(chars)}, "he": 256}, merges=["h e"])))
    write("tokenizer_config.json", dict(add_bos_token=False, add_prefix_space=False, added_tokens_decoder={str(i): t for i, t in {**old, **new}.items()}, bos_token=None,
          clean_up_tokenization_spaces=False, eos_token="<|endoftext|>", mask_token="<|MASK|>", pad_token="<|endoftext|>", tokenizer_class="Qwen2Tokenizer", unk_token=None))
    write("chat_template.jinja", "{% for m in messages %}<|im_start|>{{ m.role }}\n{{ m.content }}<|im_end|>\n{% endfor %}{% if add_generation_prompt %}<|im_start|>assistant\n{% endif %}")
    torch.manual_seed(5)
    net = Qwen3ForCausalLM(Qwen3Config(**{k: v for k, v in config.items() if k not in SKIPPED}))
    out = {}
    for name, x in net.state_dict().items():
        x = 1 + torch.rand_like(x) if x.dim() == 1 else torch.randn_like(x) * 1.5 / x.shape[-1] ** 0.5
        out[name] = x.to(torch.bfloat16).contiguous()
    save_file(out, os.path.join(folder, "model.safetensors"), metadata={"format": "pt"})
    print("PASS", folder)


class Theirs:
    @torch.no_grad()
    def __init__(s, folder):
        config = json.load(open(os.path.join(folder, "config.json"), encoding="utf8"))
        assert config["model_type"] == "sdar" and not config.get("use_sliding_window")
        s.net = Qwen3ForCausalLM(Qwen3Config(**{k: v for k, v in config.items() if k not in SKIPPED}, attn_implementation="eager")).to(torch.float32).eval()
        index = os.path.join(folder, "model.safetensors.index.json")
        files = sorted(set(json.load(open(index))["weight_map"].values())) if os.path.exists(index) else ["model.safetensors"]
        # One after the other, so that a real model is in memory only once.
        room, left = s.net.state_dict(), set(s.net.state_dict())
        for f in files:
            with safe_open(os.path.join(folder, f), "pt") as given:
                for k in given.keys():
                    assert list(room[k].shape) == list(given.get_slice(k).get_shape()), k
                    room[k].copy_(given.get_tensor(k))
                    left.discard(k)
        assert not left, left
        s.vocabulary = config["vocab_size"]

    @torch.no_grad()
    def scores(s, ids, block):
        at = torch.arange(len(ids))
        sees = at[None] <= at[:, None] // block * block + block - 1
        mask = torch.where(sees, 0.0, torch.finfo(torch.float32).min)[None, None]
        # As a mapping it is taken as it is.
        return s.net(input_ids=torch.tensor([ids]), attention_mask={"full_attention": mask}, use_cache=False).logits[0].double().numpy()


def names(folder):
    """Every token that has a text, and the token for a blank."""
    words = json.load(open(os.path.join(folder, "tokenizer.json"), encoding="utf8"))
    all_ = {i: w for w, i in words["model"]["vocab"].items()}
    all_.update({t["id"]: t["content"] for t in words["added_tokens"]})
    more = json.load(open(os.path.join(folder, "tokenizer_config.json"), encoding="utf8"))["added_tokens_decoder"]
    all_.update({int(i): t["content"] for i, t in more.items()})
    blank, = [i for i, w in all_.items() if w in ("<|MASK|>", "<MASK>")]
    return all_, blank


def compare(args):
    its, blank = names(args.folder)
    net = Theirs(args.folder)
    ends = sorted(i for i, w in its.items() if w in ("<|im_end|>", "<|endoftext|>"))
    words = AutoTokenizer.from_pretrained(args.folder, local_files_only=True, trust_remote_code=False)
    said = open(os.path.join(args.folder, "chat_template.jinja"), encoding="utf8").read()
    ids = words(words.apply_chat_template([dict(role="user", content=args.say)], chat_template=said, tokenize=False, add_generation_prompt=True), add_special_tokens=False)["input_ids"]
    size, block, rounds = net.vocabulary, args.block, args.rounds or args.block
    # That the mask is taken at all: the last token of a block changes the
    # scores of its first, and nothing of the block before.
    probe = (ids * (2 * block))[:2 * block]
    a, b = net.scores(probe, block), net.scores(probe[:-1] + [(probe[-1] + 1) % 200], block)
    assert np.abs(a[block] - b[block]).max() > 1e-3 and np.abs(a[:block] - b[:block]).max() < 1e-6, "the mask does not count"

    more = [*args.more, "--block", str(block), "--block-rounds", str(rounds), "--block-sure", str(args.sure)]
    with tempfile.TemporaryDirectory() as d:
        text = os.path.join(d, "text")
        open(text, "wb").write(args.say.encode())
        run = lambda *x: subprocess.run([args.check, args.folder, *more, *x], capture_output=True, text=True)
        p = run("tokens", text)
        if p.returncode:
            sys.exit("FAIL " + p.stderr)
        same = [int(i) for i in p.stdout.split("\n")[0].split()] == words(args.say, add_special_tokens=False)["input_ids"]
        print("the tokens of a text", "PASS" if same else "FAIL")
        to = os.path.join(d, "scores")
        p = run("blocks", to, str(args.count), *map(str, ids))
        if p.returncode:
            sys.exit("FAIL " + p.stderr)
        got = np.fromfile(to, "<f4").reshape(-1, block, size)
    lines = [[int(x) for x in line.split()] for line in p.stdout.strip().split("\n")]
    good, near, k, off, spread, made = same and len(lines) == len(got) > 0, 0, 0, [], [], list(ids)
    out = [blank] + ends[1:]
    while good and len(made) < len(ids) + args.count:
        at = len(made) // block * block
        cells = made[at:] + [-1] * (at + block - len(made))
        turn = 0
        while good and -1 in cells:
            all_ = net.scores(made[:at] + [blank if c < 0 else c for c in cells], block)[at:]
            # The check gives the best of the ends to the first of them.
            all_[:, ends[0]] = all_[:, ends].max(-1)
            all_[:, out] = -np.inf
            free = [i for i in range(block) if cells[i] < 0]
            counts = np.isfinite(all_[0])
            a, b = all_[free][:, counts], got[k][free][:, counts].astype(np.float64)
            a, b = a - a.mean(-1, keepdims=True), b - b.mean(-1, keepdims=True)
            off.append(((a - b) ** 2).mean())
            spread.append(a.std())
            share = 1 / np.exp(all_ - all_.max(-1, keepdims=True)).sum(-1)
            due = block // rounds + (turn < block % rounds)
            certain = [i for i in free if share[i] > args.sure]
            stay = certain if len(certain) >= due else sorted(free, key=lambda i: -share[i])[:due]
            mine = [int(all_[i].argmax()) if i in stay else c for i, c in enumerate(cells)]
            theirs = lines[k][1:]
            if lines[k][0] != at or mine != theirs:
                # Weights in halves may tip what lies close together: whatever
                # differs must have been a near thing.
                close = lambda i: abs(share[i] - (args.sure if len(certain) >= due else min(share[j] for j in stay))) < 0.02
                fair = lines[k][0] == at and all(m == t or (c < 0 and (close(i) if -1 in (m, t) else all_[i][m] - all_[i][t] < 0.1)) for i, (c, m, t) in enumerate(zip(cells, mine, theirs)))
                near += fair
                if not fair:
                    good = False
                    print("round %d of the block at %d differs:\n  here  %s\n  check %s\n  share %s" % (turn + 1, at, mine, theirs, " ".join("%.3f" % x for x in share)))
            cells = theirs
            turn += 1
            k += 1
        made = made[:at] + cells
    rms = np.mean(off) ** 0.5 / np.mean(spread) if off else np.inf
    ok = good and k == len(lines) and rms < args.limit and near <= max(1, k // 10)
    print(repr(words.decode([i for i in made[len(ids):] if i in its])))
    print("%d rounds for %d tokens, rms %.1e, %d near things: %s" % (k, len(made) - len(ids), rms, near, "PASS" if ok else "FAIL"))
    sys.exit(0 if ok else 1)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("what", choices=["tiny", "compare"])
    p.add_argument("paths", nargs="+")
    p.add_argument("--block", type=int, default=32)
    p.add_argument("--rounds", type=int, default=0)
    p.add_argument("--sure", type=float, default=0.85)
    p.add_argument("--count", type=int, default=96)
    p.add_argument("--limit", type=float, default=2e-2)
    p.add_argument("--say", default="What is the capital of France? Answer in one sentence.")
    cut = sys.argv.index("--") if "--" in sys.argv else len(sys.argv)
    args = p.parse_args(sys.argv[1:cut])
    args.more = sys.argv[cut + 1:]
    if args.what == "tiny":
        return tiny(*args.paths)
    args.check, args.folder = args.paths
    compare(args)


if __name__ == "__main__":
    main()
