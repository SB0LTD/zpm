"""Losses and gradients of an adapter for VoxCPM2, by PyTorch:

    python tools/train_flow_reference.py FOLDER [path/to/train_flow_check.exe]

Writes a small made-up network into FOLDER, works out what one recording teaches
an adapter, and lets our program compare its own numbers with that. A few
seconds; needs only torch and safetensors.

The network is written down here after VoxCPM (Apache-2.0, Copyright 2025
OpenBMB, github.com/OpenBMB/VoxCPM: model/voxcpm2.py, modules/locdit/
unified_cfm.py and local_dit_v2.py, modules/layers/scalar_quantization_layer.py)
and shares nothing with our program. PyTorch works in 64 bits; only the waves
that say the time are rounded to bf16, as the model works.
"""
import math, os, subprocess, sys
import torch
import torch.nn.functional as F
from safetensors.torch import save_file

WIDE, SMALL, HEADS, GROUPS, HEAD, RANK, ALPHA = 64, 32, 16, 2, 8, 4, 6.0
LATENTS, PARTS, STEPS, KNOWN = 64, 4, 24, 120
FACTORS = [1.0, 1.25, 1.5, 2.0]
STACKS = {"base_lm.": (2, WIDE, 96), "residual_lm.": (1, WIDE, 96), "feat_decoder.estimator.decoder.": (2, SMALL, 64), "feat_encoder.encoder.": (1, SMALL, 64)}


def norm(x, gain):
    return x / torch.sqrt((x * x).mean(-1, keepdim=True) + 1e-5) * gain


def product(net, lora, name, x):
    y = x @ net[name + ".weight"].T
    p = "base_model.model." + name
    if p + ".lora_A.weight" in lora:
        y = y + (x @ lora[p + ".lora_A.weight"].T) @ lora[p + ".lora_B.weight"].T * (ALPHA / RANK)
    return y


def through(net, lora, prefix, x, causal, places):
    """x [texts][tokens][width]"""
    layers, width, _ = STACKS[prefix]
    many, n, _ = x.shape
    f = torch.tensor([10000.0 ** (-2 * k / HEAD) / FACTORS[k] for k in range(HEAD // 2)], dtype=torch.float64)
    a = torch.arange(n, dtype=torch.float64)[:, None] * f * (1 if places else 0)
    a = torch.cat([a, a], -1)

    def turned(y):
        return y * a.cos() + torch.cat([-y[..., HEAD // 2:], y[..., :HEAD // 2]], -1) * a.sin()

    hidden = torch.triu(torch.ones(n, n, dtype=torch.bool), 1) if causal else torch.zeros(n, n, dtype=torch.bool)
    for i in range(layers):
        at = f"{prefix}layers.{i}."
        y = norm(x, net[at + "input_layernorm.weight"])
        q = turned(product(net, lora, at + "self_attn.q_proj", y).view(many, n, HEADS, HEAD).transpose(1, 2))
        k = turned(product(net, lora, at + "self_attn.k_proj", y).view(many, n, GROUPS, HEAD).transpose(1, 2)).repeat_interleave(HEADS // GROUPS, 1)
        v = product(net, lora, at + "self_attn.v_proj", y).view(many, n, GROUPS, HEAD).transpose(1, 2).repeat_interleave(HEADS // GROUPS, 1)
        s = (q @ k.transpose(-1, -2) / math.sqrt(HEAD)).masked_fill(hidden, -math.inf)
        y = (s.softmax(-1) @ v).transpose(1, 2).reshape(many, n, HEADS * HEAD)
        x = x + product(net, lora, at + "self_attn.o_proj", y)
        y = norm(x, net[at + "post_attention_layernorm.weight"])
        y = F.silu(product(net, lora, at + "mlp.gate_proj", y)) * product(net, lora, at + "mlp.up_proj", y)
        x = x + product(net, lora, at + "mlp.down_proj", y)
    return norm(x, net[prefix + "norm.weight"])


def dense(net, name, x):
    y = x @ net[name + ".weight"].T
    return y + net[name + ".bias"] if name + ".bias" in net else y


def hear(net, sound):
    n = sound.shape[0]
    rows = dense(net, "feat_encoder.in_proj", sound.view(n, PARTS, LATENTS))
    rows = torch.cat([net["feat_encoder.special_token"].view(1, 1, SMALL).expand(n, 1, SMALL), rows], 1)
    return dense(net, "enc_to_lm_proj", through(net, {}, "feat_encoder.encoder.", rows, False, True)[:, 0])


def waves(t):
    half = SMALL // 2
    t = t.to(torch.bfloat16)
    f = torch.exp(torch.arange(half, dtype=torch.bfloat16) * -(math.log(10000) / (half - 1)))
    x = 1000 * t[:, None] * f[None]
    return torch.cat([x.sin(), x.cos()], -1).double()


def said_of_time(net, name, t):
    at = "feat_decoder.estimator." + name
    return dense(net, at + ".linear_2", F.silu(dense(net, at + ".linear_1", waves(t))))


def main():
    folder = sys.argv[1]
    os.makedirs(folder, exist_ok=True)
    g = torch.Generator().manual_seed(11)

    def made(*shape, size=0.1, around=0.0):
        return (torch.randn(*shape, generator=g) * size + around).float()

    net, lora = {}, {}
    for prefix, (layers, width, inner) in STACKS.items():
        net[prefix + "norm.weight"] = made(width, around=1.0)
        for i in range(layers):
            at = f"{prefix}layers.{i}."
            net[at + "input_layernorm.weight"] = made(width, around=1.0)
            net[at + "post_attention_layernorm.weight"] = made(width, around=1.0)
            for name, rows, cols in [("self_attn.q_proj", HEADS * HEAD, width), ("self_attn.k_proj", GROUPS * HEAD, width), ("self_attn.v_proj", GROUPS * HEAD, width), ("self_attn.o_proj", width, HEADS * HEAD),
                                     ("mlp.gate_proj", inner, width), ("mlp.up_proj", inner, width), ("mlp.down_proj", width, inner)]:
                net[at + name + ".weight"] = made(rows, cols)
                if prefix != "feat_encoder.encoder.":
                    lora["base_model.model." + at + name + ".lora_A.weight"] = made(RANK, cols)
                    lora["base_model.model." + at + name + ".lora_B.weight"] = made(rows, RANK)
    net["base_lm.embed_tokens.weight"] = made(KNOWN, WIDE, size=0.3)
    net["feat_encoder.special_token"] = made(1, 1, 1, SMALL, size=0.3)
    net["stop_head.weight"] = made(2, WIDE)
    e = "feat_decoder.estimator."
    for name, out, into in [("feat_encoder.in_proj", SMALL, LATENTS), ("enc_to_lm_proj", WIDE, SMALL), ("fsq_layer.in_proj", STEPS, WIDE), ("fsq_layer.out_proj", WIDE, STEPS), ("fusion_concat_proj", WIDE, 2 * WIDE),
                            ("lm_to_dit_proj", SMALL, WIDE), ("res_to_dit_proj", SMALL, WIDE), ("stop_proj", WIDE, WIDE), (e + "in_proj", SMALL, LATENTS), (e + "cond_proj", SMALL, LATENTS), (e + "out_proj", LATENTS, SMALL),
                            (e + "time_mlp.linear_1", SMALL, SMALL), (e + "time_mlp.linear_2", SMALL, SMALL), (e + "delta_time_mlp.linear_1", SMALL, SMALL), (e + "delta_time_mlp.linear_2", SMALL, SMALL)]:
        net[name + ".weight"] = made(out, into)
        net[name + ".bias"] = made(out)
    frames, before = 9, 4
    letters = torch.randint(0, 100, (13,), generator=g)
    sound = made(frames, PARTS * LATENTS, size=1.0)
    voice = made(before, PARTS * LATENTS, size=1.0)
    noise = made(frames, PARTS * LATENTS, size=1.0)
    # (numbers that bf16 holds)
    times = torch.randint(1, 63, (frames,), generator=g).float() / 64
    dropped = torch.tensor([0, 0, 1, 0, 0, 0, 0, 1, 0]).float()
    save_file(net, os.path.join(folder, "network.safetensors"))
    save_file(lora, os.path.join(folder, "adapter.safetensors"))
    save_file({"factors": torch.tensor(FACTORS), "letters": letters.float(), "sound": sound, "voice": voice, "noise": noise, "times": times, "dropped": dropped, "scale": torch.tensor([ALPHA / RANK])}, os.path.join(folder, "case.safetensors"))

    net = {k: v.double() for k, v in net.items()}
    lora = {k: v.double().requires_grad_() for k, v in lora.items()}
    sound, voice, noise, times = sound.double(), voice.double(), noise.double(), times.double()
    heard = hear(net, sound)

    def word(*ids):
        return net["base_lm.embed_tokens.weight"][torch.tensor(ids)]

    # [103] the voice [104] the text [101] the sound
    x = torch.cat([word(103), hear(net, voice), word(104), word(*letters.tolist()), word(101), heard])
    is_sound = torch.zeros(len(x), dtype=torch.bool)
    is_sound[1:1 + before] = True
    is_sound[-frames:] = True
    said = through(net, lora, "base_lm.", x[None], True, True)[0]
    level = torch.tanh(dense(net, "fsq_layer.in_proj", said))
    level = level + (torch.round(level * 9) / 9 - level).detach()
    rounded = dense(net, "fsq_layer.out_proj", level)
    said = torch.where(is_sound[:, None], rounded, said)
    also = torch.where(is_sound[:, None], x, torch.zeros_like(x))
    rest = through(net, lora, "residual_lm.", dense(net, "fusion_concat_proj", torch.cat([said, also], -1))[None], True, False)[0]
    # The place before each frame leads it.
    at = slice(len(x) - frames - 1, len(x) - 1)
    keep = (1 - dropped.double())[:, None]
    lead = [dense(net, "lm_to_dit_proj", said[at]) * keep, dense(net, "res_to_dit_proj", rest[at]) * keep]
    clean = sound.view(frames, PARTS, LATENTS)
    z = noise.view(frames, PARTS, LATENTS)
    earlier = torch.cat([torch.zeros_like(clean[:1]), clean[:-1]])
    t = times[:, None, None]
    seen = torch.cat([lead[0][:, None], lead[1][:, None], (said_of_time(net, "time_mlp", times) + said_of_time(net, "delta_time_mlp", torch.zeros(frames)))[:, None],
                      dense(net, e + "cond_proj", earlier), dense(net, e + "in_proj", (1 - t) * clean + t * z)], 1)
    way = dense(net, e + "out_proj", through(net, lora, e + "decoder.", seen, False, True)[:, -PARTS:])
    flow = ((way - (z - clean)) ** 2).mean()
    ends = dense(net, "stop_head", F.silu(dense(net, "stop_proj", said[at])))
    stop = F.cross_entropy(ends, torch.tensor([0] * (frames - 1) + [1]))
    (flow + stop).backward()
    wanted = {k: v.grad.float() for k, v in lora.items()}
    wanted["flow"] = flow.detach().float().reshape(1)
    wanted["stop"] = stop.detach().float().reshape(1)
    wanted["heard"] = heard.float()
    save_file(wanted, os.path.join(folder, "wanted.safetensors"))
    print(f"flow {flow.item():.6f}, stop {stop.item():.6f}, {len(lora)} gradients, in {folder}")
    if len(sys.argv) > 2:
        sys.exit(subprocess.run([sys.argv[2], folder]).returncode)


main()
