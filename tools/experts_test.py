"""Proves tools/expert_check.sig and the cut of export_model against a
calculation of its own in numpy.

    experts_test.py small CHECK EXPORT
    experts_test.py real CHECK EXPORT MODEL.gguf TEXT [SAMPLES]

`small`, with models of random numbers made here, one for each family:
  1. the scores and tokens of every expert, with every number as f32 and on
     the fast paths, against decoder_test.scores;
  2. the choice, and that the kept experts are in the new file byte for byte;
  3. the new file run by the program against the calculation here;
  4. samples that the model writes itself: as many tokens as there have to be,
     the same ones for the same seed;
  5. the same models in small types (Q8_0, Q6_K, Q5_K, Q4_K, Q4_0): every
     weight of the experts that stay and of all other tensors is in the new
     file byte for byte, and its loss is that of the whole file with the
     others shut off for every token.
`real` cuts MODEL by its scores and, for comparison, the same number of experts
drawn at random, and says how well each foresees TEXT, which must be a text the
samples do not have. By scores has to be better. It needs room for two smaller
models; everything made here is taken away again.

CHECK is tools/expert_check.sig, EXPORT is tools/export_model.sig. A stage that
compared nothing fails.
"""
import json, os, subprocess, sys, tempfile, time
import numpy as np
import decoder_test as D

TEXTS = ["Small numbers are put in a row, and a sum is found by it.", "Was ist das? Ein Satz auf Deutsch, kurz und klar.",
         "for i in range(10): print(i * i)", "A river runs to a bay; many boats lay in it all day long."]
FAMILIES = "granitemoe", "qwen3moe", "mixtral", "qwen2moe"
# (the family, the type asked for, what the experts are stored in)
SMALL = (("granitemoe", "Q8_0", {8}), ("qwen3moe", "Q6_K", {14}), ("mixtral", "Q5_K_M", {13, 14}), ("qwen2moe", "Q4_K_M", {12, 14}), ("granitemoe", "Q4_0", {2}))
compared = 0


def same(what, good, said=""):
    global compared
    compared += 1
    if not good:
        sys.exit("WRONG: %s %s" % (what, said))


def run(program, *args, fails=None):
    p = subprocess.run([program, *map(str, args)], stdin=subprocess.DEVNULL, capture_output=True)
    lines = [json.loads(x) for x in p.stdout.decode("utf8").splitlines() if x.strip()]
    if fails:
        same("refusal " + fails, p.returncode == 1 and lines[-1].get("code") == fails, lines[-1:])
    elif p.returncode or lines[-1]["ev"] != "done":
        sys.exit("%s ended with %d: %s %s" % (program, p.returncode, lines[-1:], p.stderr.decode("utf8", "replace")[-2000:]))
    return lines


def of(lines, kind):
    return [x for x in lines if x["ev"] == kind]


def report(path):
    return json.load(open(path, encoding="utf8"))


def loss_of(s, ids):
    """The mean of -log p of every token but the first."""
    p = s - s.max(-1, keepdims=True)
    p -= np.log(np.exp(p).sum(-1, keepdims=True))
    return -p[np.arange(len(ids) - 1), ids[1:]].mean()


def pieces(path, name, experts=None):
    """The bytes of each expert of a tensor; without `experts` all of them."""
    g = path if isinstance(path, D.Gguf) else D.Gguf(path)
    dims, kind, at = g.tensors[name]
    block, size = {0: (1, 4), 1: (1, 2), 30: (1, 2), 2: (32, 18), 3: (32, 20), 6: (32, 22), 8: (32, 34), 12: (256, 144), 13: (256, 176), 14: (256, 210)}[kind]
    assert experts in (None, dims[-1]), (name, dims)
    n = int(np.prod(dims)) // block * size
    return np.array(g.raw[g.data + at:g.data + at + n]).reshape(experts or 1, -1)


def small(check, export, folder):
    file = lambda name: os.path.join(folder, name)
    rows, plain = file("rows.jsonl"), file("plain.txt")
    with open(rows, "w", encoding="utf8", newline="\n") as f:
        for t in TEXTS:
            f.write(json.dumps({"text": t}) + "\n")
    open(plain, "w", newline="\n").write(TEXTS[0])
    for family in FAMILIES:
        model = file(family + ".gguf")
        D.make_noise(model, family)
        g = D.Gguf(model)
        arch, layers, experts, used = g.keys["general.architecture"], g.get("block_count"), g.get("expert_count"), g.get("expert_used_count")
        with_router = [i for i in range(layers) if "blk.%d.ffn_gate_inp.weight" % i in g.tensors]

        # 1. The tokens are bytes: no text has "he" in it.
        sums, counts = np.zeros((layers, experts)), np.zeros((layers, experts), int)

        def take(i, e, share, gave):
            sums[i, e] += (share * np.sqrt((gave * gave).sum(-1))).sum()
            counts[i, e] += len(share)
        for t in TEXTS:
            assert "he" not in t
            D.scores(g, list(t.encode()), answers=take)
        want = sums / np.maximum(counts, 1)
        apart = {}
        for way in "exact", "fast":
            out = file("%s-%s.json" % (family, way))
            run(check, "--model", model, "--percent", 25, "--out", out, "--texts", rows, "--length", 64, *["--exact"] * (way == "exact"))
            r = report(out)
            same("layers", [x["layer"] for x in r["layers"]] == with_router, r["layers"][:1])
            same("numbers", (r["experts"], r["used"], r["stay"], r["samples"]) == (experts, used, experts * 3 // 4, len(TEXTS)))
            got, tokens = (np.array([x[k] for x in r["layers"]]) for k in ("scores", "tokens"))
            # (one tied token moves the mean of an expert that saw only a few)
            apart[way] = (np.abs(got - want[with_router]) / want[with_router].max(1, keepdims=True) * (counts[with_router] >= 20)).max()
            if way == "exact":
                # Two experts can be as good as even for a token: then rounding decides.
                other = np.abs(tokens - counts[with_router]).sum() / 2
                same("tokens of each expert", (tokens.sum(1) == counts[with_router].sum(1)).all() and other <= 0.005 * tokens.sum(), other)
                even = tokens == counts[with_router]
                assert even.mean() > 0.7
                # A token that went elsewhere changes all layers behind it: until then the numbers are close.
                off = np.abs(got - want[with_router]) / want[with_router].max(1, keepdims=True) * even
                until = 1 + next((i for i, x in enumerate(even) if not x.all()), len(even) - 1)
                assert until >= 2
                apart[way] = off[:until].max()
                same("scores behind it", off.max() < 3e-2, off.max())
            for x in r["layers"]:
                best = sorted(sorted(range(experts), key=lambda e: (-x["scores"][e], -x["tokens"][e], e))[:r["stay"]])
                same("choice", x["kept"] == best, x)
        same("scores", apart["exact"] < 2e-3 and apart["fast"] < 3e-2, apart)

        # 2. and 3. For half of them the scores are not measured again.
        for percent in 25, 50:
            out = file(family + "-exact.json")
            lines = run(check, "--model", model, "--percent", percent, "--out", out, "--texts", rows, "--length", 64, "--exact")
            same("the report is used again", not of(lines, "progress") and len(of(lines, "note")) == 1, lines)
            r, name = report(out), "%s-%d" % (family, percent)
            args = ["--source", model, "--out", folder, "--name", name, "--leave-out", percent]
            plan = run(export, *args, "--plan")
            same("the plan knows the experts", [(x["all"], x["used"]) for x in of(plan, "experts")] == [(experts, used)])
            run(export, *args, fails="ExpertReport")
            run(export, *args, "--experts", out)
            cut = file(name + ".gguf")
            same("size", os.path.getsize(cut) == of(plan, "file")[0]["bytes"])
            h = D.Gguf(cut)
            same("counts", (h.get("expert_count"), h.get("expert_used_count")) == (r["stay"], used))
            same("other keys", {k: v for k, v in g.keys.items() if not k.endswith(".expert_count")} == {k: v for k, v in h.keys.items() if not k.endswith(".expert_count")})
            for x in r["layers"]:
                for t in "ffn_gate_inp", "ffn_gate_exps", "ffn_up_exps", "ffn_down_exps":
                    n = "blk.%d.%s.weight" % (x["layer"], t)
                    same(n, (pieces(model, n, experts)[x["kept"]] == pieces(cut, n, r["stay"])).all())
            loss = of(run(check, "--model", cut, "--loss", plain, "--length", 128, "--exact"), "loss")[0]
            ids = list(TEXTS[0].encode())
            mine = loss_of(D.scores(h, ids), ids)
            same("the smaller model's loss", loss["tokens"] == len(ids) - 1 and abs(loss["loss"] - mine) < 1e-3, (loss, mine))
            del h
        run(check, "--model", model, "--percent", 75, "--out", file("x.json"), fails="TooFewExperts")

        # 4.
        twice = []
        for name in "a.json", "b.json":
            run(check, "--model", model, "--percent", 25, "--out", file(name), "--samples", 5, "--length", 64, "--seed", 3)
            twice.append(report(file(name))["layers"])
            os.remove(file(name))
        same("own samples", all(sum(x["tokens"]) == 5 * 64 * used for x in twice[0]) and twice[0] == twice[1])
        del g
        print("%-10s scores apart: %.1e as f32, %.1e on the fast paths" % (family, apart["exact"], apart["fast"]))
    for family, kind, stored in SMALL:
        quantised(check, export, folder, rows, plain, family, kind, stored)
    D.make_noise(file("plain.gguf"), "qwen3")
    run(check, "--model", file("plain.gguf"), "--percent", 25, "--out", file("x.json"), fails="NoExperts")
    same("something was compared", compared > 80 * len(FAMILIES), compared)
    print("%d comparisons, all good" % compared)


def quantised(check, export, folder, rows, plain, family, kind, stored):
    """5. for one family and type."""
    file = lambda name: os.path.join(folder, name)
    whole, name = file("%s-wide.gguf" % family), "%s-wide" % family
    D.make_noise(whole, family, wide=True)
    run(export, "--source", whole, "--out", folder, "--name", name, "--type", kind)
    model, out = file("%s-%s.gguf" % (name, kind)), file("%s-%s.json" % (name, kind))
    g = D.Gguf(model)
    parts = "ffn_gate_inp", "ffn_gate_exps", "ffn_up_exps", "ffn_down_exps"
    experts = g.get("expert_count")
    same("the experts are in " + kind, {t[1] for n, t in g.tensors.items() if "_exps." in n} == stored)
    ids = list(TEXTS[0].encode())
    full = loss_of(D.scores(g, ids), ids)
    for percent in 25, 50:
        # (another name each time: Windows keeps a file that numpy has open)
        less = "%s-%s-%d" % (name, kind, percent)
        cut = file(less + ".gguf")
        run(check, "--model", model, "--percent", percent, "--out", out, "--texts", rows, "--length", 64, "--exact")
        run(export, "--source", model, "--out", folder, "--name", less, "--leave-out", percent, "--experts", out)
        r, h = report(out), D.Gguf(cut)
        same("the same tensors", list(sorted(g.tensors)) == list(sorted(h.tensors)))
        kept = {"blk.%d.%s.weight" % (x["layer"], t): x["kept"] for x in r["layers"] for t in parts}
        for n, (dims, stands, _) in g.tensors.items():
            same("type of " + n, h.tensors[n][1] == stands)
            if n in kept:
                same(n, (pieces(g, n, experts)[kept[n]] == pieces(h, n, r["stay"])).all())
            else:
                same(n, h.tensors[n][0] == dims and (pieces(g, n) == pieces(h, n)).all())
        gone = {x["layer"]: [e for e in range(experts) if e not in x["kept"]] for x in r["layers"]}
        shut, mine = loss_of(D.scores(g, ids, without=gone), ids), loss_of(D.scores(h, ids), ids)
        same("the loss is that with the others shut off", abs(shut - mine) < 1e-9 and shut != full, (shut, mine, full))
        # These models of noise make much of every rounding, small types most. So the
        # yardstick is what 16-bit products, as on a card, change: the program, which
        # has only its last digits else, must stay within a third of that.
        off, sixteen = [], []
        for text in TEXTS[::-1]:
            open(plain, "w", newline="\n").write(text)
            some = list(text.encode())
            mine = loss_of(D.scores(h, some), some)
            loss = of(run(check, "--model", cut, "--loss", plain, "--length", 128, "--exact"), "loss")[0]["loss"]
            off.append(loss - mine)
            sixteen.append(loss_of(D.scores(h, some, coarse=True), some) - mine)
        off, sixteen = (float(np.sqrt(np.mean(np.square(x)))) for x in (off, sixteen))
        same("the program finds the same", off < sixteen / 3, (off, sixteen))
        fast = of(run(check, "--model", cut, "--loss", plain, "--length", 128), "loss")[0]["loss"]
        print("%-10s %-6s %d of %d experts: loss %.4f (shut off %.4f, all %.4f), %.4f on the fast paths; apart %.1e, 16 bits %.1e" % (family, kind, r["stay"], experts, loss, shut, full, fast, off, sixteen))
        del h


def real(check, export, folder, model, text, samples=128):
    file = lambda name: os.path.join(folder, name)
    loss = lambda path: of(run(check, "--model", path, "--loss", text, "--length", 512, "--samples", 24), "loss")[0]
    whole = loss(model)
    same("tokens", whole["tokens"] > 1000, whole)
    print("the whole model: loss %.4f over %d tokens, %d MB" % (whole["loss"], whole["tokens"], os.path.getsize(model) >> 20), flush=True)
    for percent in 25, 50:
        out, start = file("report.json"), time.time()
        run(check, "--model", model, "--percent", percent, "--out", out, "--samples", samples)
        took = time.time() - start
        r, random = report(out), np.random.default_rng(percent)
        got = {}
        for way in "by scores", "at random":
            if way == "at random":
                for x in r["layers"]:
                    x["kept"] = sorted(int(e) for e in random.choice(r["experts"], r["stay"], replace=False))
                json.dump(r, open(out, "w", encoding="utf8"))
            run(export, "--source", model, "--out", folder, "--name", "cut", "--leave-out", percent, "--experts", out)
            got[way] = loss(file("cut.gguf"))["loss"]
            size = os.path.getsize(file("cut.gguf"))
            os.remove(file("cut.gguf"))
            print("%d of %d experts, %s: loss %.4f, %d MB" % (r["stay"], r["experts"], way, got[way], size >> 20), flush=True)
        print("the check took %.0f s" % took)
        same("%d percent by scores is better than at random" % percent, got["by scores"] < got["at random"], got)
        os.remove(out)


if __name__ == "__main__":
    if len(sys.argv) < 4 or sys.argv[1] not in ("small", "real") or (sys.argv[1] == "real") != (len(sys.argv) > 4):
        sys.exit(__doc__)
    check, export = map(os.path.abspath, sys.argv[2:4])
    # The memory maps of numpy may outlive their use for a moment.
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as folder:
        {"small": small, "real": real}[sys.argv[1]](check, export, folder, *sys.argv[4:])
