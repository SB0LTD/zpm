"""Holds the heads that guess ahead (src/train/ahead.sig) against PyTorch.

    train_ahead_check OUT
    python tools/train_ahead_reference.py OUT

Needs torch and safetensors. The forward passes are written after the public
descriptions, with PyTorch's own gradients behind them:
  eagle3  SafeAILab/EAGLE, eagle/traineagle3/cnets.py (Apache-2.0)
  mtp     vLLM, models/qwen3_5_mtp.py (Apache-2.0)
  dspark  NVIDIA NeMo Automodel, the DSpark draft and its loss (Apache-2.0)
Prints a line for each kind and PASS when all gradients agree.
"""
import json
import math
import pathlib
import sys

import torch
import torch.nn.functional as F
from safetensors.torch import load_file

torch.set_default_dtype(torch.float64)
EPS = 1e-6


def norm(x, gain):
    return x * torch.rsqrt(x.pow(2).mean(-1, keepdim=True) + EPS) * gain.view(-1)


class Kind:
    def __init__(self, folder):
        self.s = json.loads((folder / "shape.json").read_text())
        raw = load_file(folder / "numbers.safetensors")
        self.x = {k: v.double() for k, v in raw.items() if not k.startswith(("w.", "g."))}
        self.w = {k[2:]: v.double().requires_grad_(True) for k, v in raw.items() if k.startswith("w.")}
        self.g = {k[2:]: v.double() for k, v in raw.items() if k.startswith("g.")}
        self.tokens = self.x["tokens"].long().view(-1)
        self.counts = self.x["counts"].view(-1) > 0
        self.lead = "mtp." if self.s["kind"] == "mtp" else ""

    def p(self, name):
        return self.w[self.lead + name + ".weight"]

    def turn(self, x, places):
        """x: rows, heads, head."""
        t = self.x["turns"].view(-1)
        half = len(t)
        a = places[:, None].double() * t[None]
        c, s = a.cos()[:, None], a.sin()[:, None]
        u, v, rest = x[..., :half], x[..., half:2 * half], x[..., 2 * half:]
        return torch.cat([u * c - v * s, v * c + u * s, rest], -1)

    def layer(self, i, h, x, places, more=None, more_places=None, mask=None):
        """h: what queries, keys and values are made from; x goes around.
        `more`: rows that only give keys, before those of h."""
        s, at = self.s, f"layers.{i}."
        n = len(h)
        q = h @ self.p(at + "self_attn.q_proj").T
        gates = None
        if s["gated"]:
            q, gates = q.view(n, s["heads"], 2 * s["head"]).chunk(2, -1)
        q = q.reshape(n, s["heads"], s["head"])
        from_ = h if more is None else torch.cat([more, h])
        at_places = places if more is None else torch.cat([more_places, places])
        k = (from_ @ self.p(at + "self_attn.k_proj").T).view(len(from_), s["groups"], s["head"])
        v = (from_ @ self.p(at + "self_attn.v_proj").T).view(len(from_), s["groups"], s["head"])
        if s["qk_norm"]:
            q, k = norm(q, self.p(at + "self_attn.q_norm")), norm(k, self.p(at + "self_attn.k_norm"))
        q, k = self.turn(q, places), self.turn(k, at_places)
        each = s["heads"] // s["groups"]
        k, v = k.repeat_interleave(each, 1), v.repeat_interleave(each, 1)
        score = torch.einsum("qhd,khd->hqk", q, k) / math.sqrt(s["head"])
        share = score.masked_fill(~mask, -torch.inf).softmax(-1)
        seen = torch.einsum("hqk,khd->qhd", share, v)
        if gates is not None:
            seen = seen * gates.sigmoid()
        mid = x + seen.reshape(n, -1) @ self.p(at + "self_attn.o_proj").T
        y = norm(mid, self.p(at + "post_attention_layernorm"))
        z = F.silu(y @ self.p(at + "mlp.gate_proj").T) * (y @ self.p(at + "mlp.up_proj").T)
        return mid + z @ self.p(at + "mlp.down_proj").T

    def rounds(self):
        """All rounds at once would need a mask of its own; here each round is
        a row of keys more, as the makers do it."""
        s, n = self.s, len(self.tokens) - 1
        eagle = s["kind"] == "eagle3"
        table = self.x["table"]
        out = self.p("lm_head") if eagle else self.x["big_out"]
        target = (self.x["last"] @ self.x["big_out"].T).softmax(-1)
        total, weights = 0.0, 0.0
        state = self.x["taps"][:n]
        if eagle:
            state = state @ self.p("fc").T
        hs, places = [], []
        for r in range(s["rounds"]):
            m = n - r
            word = table[self.tokens[r + 1:r + 1 + m]]
            if eagle:
                x = state[:m]
                h = torch.cat([norm(word, self.p("layers.0.input_layernorm")), norm(x, self.p("layers.0.hidden_norm"))], -1)
            else:
                x = torch.cat([norm(word, self.p("pre_fc_norm_embedding")), norm(state[:m], self.p("pre_fc_norm_hidden"))], -1) @ self.p("fc").T
                h = norm(x, self.p("layers.0.input_layernorm"))
            hs.append(h)
            places.append(torch.arange(m) + r)
            # Row t sees the first round up to t, and of the others its own.
            mask = torch.cat([torch.arange(n)[None] <= torch.arange(m)[:, None]] + [torch.arange(n - j)[None] == torch.arange(m)[:, None] for j in range(1, r + 1)], 1)
            if r == 0:
                made = self.layer(0, h, x, places[0], mask=mask)
            else:
                made = self.layer(0, h, x, places[r], torch.cat(hs[:r]), torch.cat(places[:r]), mask)
            hidden = norm(made, self.p("norm"))
            state = made if eagle else hidden
            logs = (hidden @ out.T).log_softmax(-1)
            for t in range(m):
                p = t + r + 1
                if self.counts[p]:
                    total = total - 0.8 ** r * (target[p] * logs[t]).sum()
                    weights += 0.8 ** r
        return total / weights

    def blocks(self):
        s, b = self.s, self.s["block"]
        anchors = self.x["anchors"].long().view(-1).tolist()
        n = max(anchors)
        out = self.x["big_out"]
        target = (self.x["last"] @ out.T).softmax(-1)
        context = norm(self.x["taps"][:n] @ self.p("fc").T, self.p("hidden_norm"))
        total, weights = 0.0, 0.0
        for a in anchors:
            x = self.x["table"][torch.tensor([int(self.tokens[a])] + [s["mask"]] * (b - 1))]
            places = torch.arange(b) + a
            mask = torch.cat([torch.arange(n)[None].expand(b, n) < a, torch.ones(b, b, dtype=torch.bool)], 1)
            for i in range(s["layers"]):
                x = self.layer(i, norm(x, self.p(f"layers.{i}.input_layernorm")), x, places, context, torch.arange(n), mask)
            x = norm(x, self.p("norm"))
            for k in range(b):
                if a + k + 1 >= len(self.tokens) or not self.counts[a + k]:
                    break
                m = self.p("markov_head.markov_w1")[self.tokens[a + k]]
                scores = out @ x[k] + self.p("markov_head.markov_w2") @ m
                q = scores.softmax(-1)
                apart = (q - target[a + k]).abs().sum()
                word = -scores.log_softmax(-1)[self.tokens[a + k + 1]]
                sure = (self.p("confidence_head.proj").view(-1) * torch.cat([x[k], m])).sum() + self.w["confidence_head.proj.bias"].view(())
                taken = (1 - 0.5 * apart).clamp(0, 1).detach()
                w = math.exp(-k / 4.0)
                total = total + w * (0.1 * word + 0.9 * apart + F.binary_cross_entropy_with_logits(sure, taken))
                weights += w
        return total / weights


def main():
    good = True
    for name in ("mtp", "eagle3", "dspark"):
        k = Kind(pathlib.Path(sys.argv[1]) / name)
        loss = k.blocks() if name == "dspark" else k.rounds()
        loss.backward()
        want = float(k.x["loss"].view(-1)[0])
        off = abs(float(loss) - want) / abs(want)
        worst, which = 0.0, ""
        for key, w in k.w.items():
            g = torch.zeros_like(w) if w.grad is None else w.grad
            far = float((g - k.g[key]).norm() / g.norm().clamp_min(1e-9))
            if far > worst:
                worst, which = far, key
        fine = off < 1e-5 and worst < 1e-3
        good = good and fine
        print(f"{name}: loss {float(loss):.6f}, off by {off:.1e}; the worst gradient is off by {worst:.1e} ({which}){'' if fine else '  WRONG'}")
    print("PASS" if good else "FAIL")
    return 0 if good else 1


if __name__ == "__main__":
    sys.exit(main())
