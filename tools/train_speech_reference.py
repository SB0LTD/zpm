"""Loss and gradients of an adapter for Chatterbox's speech network, by PyTorch:

    python tools/train_speech_reference.py FOLDER [path/to/train_speech_check.exe]

Writes a small made-up network into FOLDER, works out what one recording teaches
an adapter, and lets our program compare its own numbers with that. A few
seconds; needs only torch and safetensors.

The network is written down here from the papers and the published layout, and
shares nothing with our program: Llama's layers (RMS norm, rotary places with
the stretch of Llama 3.1, SiLU gate) and the input of Chatterbox's T3 (MIT
License, Copyright (c) 2025 Resemble AI, models/t3/t3.py). What is learned is
the next number of sound after each one, and the end after the last.
"""
import math, os, subprocess, sys
import torch
from safetensors.torch import save_file

WIDTH, LAYERS, INNER, HEAD, RANK, ALPHA = 128, 2, 192, 64, 4, 6.0
START, STOP, NUMBERS = 6561, 6562, 6600


def turns(places):
    out = []
    for k in range(HEAD // 2):
        f = 500000.0 ** (-2 * k / HEAD)
        long = 2 * math.pi / f
        if long > 8192:
            f = f / 8
        elif long > 8192 / 4:
            part = (8192 / long - 1) / 3
            f = (1 - part) * f / 8 + part * f
        out.append(f)
    a = torch.arange(places, dtype=torch.float64)[:, None] * torch.tensor(out, dtype=torch.float64)
    return torch.cat([a, a], -1)


def turned(x, a):
    half = torch.cat([-x[..., HEAD // 2:], x[..., :HEAD // 2]], -1)
    return x * a.cos() + half * a.sin()


def norm(x, gain):
    return x / torch.sqrt((x * x).mean(-1, keepdim=True) + 1e-5) * gain


def product(net, lora, name, x):
    y = x @ net[name + ".weight"].T
    p = "base_model.model." + name
    return y + (x @ lora[p + ".lora_A.weight"].T) @ lora[p + ".lora_B.weight"].T * (ALPHA / RANK)


def run(net, lora, x):
    n, heads = x.shape[0], WIDTH // HEAD
    a = turns(n)
    hidden = torch.triu(torch.ones(n, n, dtype=torch.bool), 1)
    for i in range(LAYERS):
        at = f"tfmr.layers.{i}."
        y = norm(x, net[at + "input_layernorm.weight"])
        q, k, v = (product(net, lora, at + f"self_attn.{c}_proj", y).view(n, heads, HEAD).transpose(0, 1) for c in "qkv")
        s = turned(q, a) @ turned(k, a).transpose(1, 2) / math.sqrt(HEAD)
        y = (s.masked_fill(hidden, -math.inf).softmax(-1) @ v).transpose(0, 1).reshape(n, WIDTH)
        x = x + product(net, lora, at + "self_attn.o_proj", y)
        y = norm(x, net[at + "post_attention_layernorm.weight"])
        y = torch.nn.functional.silu(product(net, lora, at + "mlp.gate_proj", y)) * product(net, lora, at + "mlp.up_proj", y)
        x = x + product(net, lora, at + "mlp.down_proj", y)
    return norm(x, net["tfmr.norm.weight"])


def main():
    folder = sys.argv[1]
    os.makedirs(folder, exist_ok=True)
    g = torch.Generator().manual_seed(7)

    def made(*shape, size=0.1, around=0.0):
        # (rounded as the files hold it, then worked with in 64 bits)
        return (torch.randn(*shape, generator=g) * size + around).float()

    net = {
        "speech_head.weight": made(NUMBERS, WIDTH), "speech_emb.weight": made(NUMBERS, WIDTH, size=0.3),
        "speech_pos_emb.emb.weight": made(1100, WIDTH), "text_emb.weight": made(50, WIDTH, size=0.3),
        "text_pos_emb.emb.weight": made(100, WIDTH), "cond_enc.emotion_adv_fc.weight": made(WIDTH, 1),
        "tfmr.norm.weight": made(WIDTH, around=1.0),
    }
    lora = {}
    for i in range(LAYERS):
        at = f"tfmr.layers.{i}."
        net[at + "input_layernorm.weight"] = made(WIDTH, around=1.0)
        net[at + "post_attention_layernorm.weight"] = made(WIDTH, around=1.0)
        for name, rows, cols in [("self_attn.q_proj", WIDTH, WIDTH), ("self_attn.k_proj", WIDTH, WIDTH), ("self_attn.v_proj", WIDTH, WIDTH), ("self_attn.o_proj", WIDTH, WIDTH),
                                 ("mlp.gate_proj", INNER, WIDTH), ("mlp.up_proj", INNER, WIDTH), ("mlp.down_proj", WIDTH, INNER)]:
            net[at + name + ".weight"] = made(rows, cols)
            lora["base_model.model." + at + name + ".lora_A.weight"] = made(RANK, cols)
            lora["base_model.model." + at + name + ".lora_B.weight"] = made(rows, RANK)
    voice = made(33, WIDTH, size=0.3)
    letters = torch.randint(0, 50, (17,), generator=g)
    numbers = torch.randint(0, START, (60,), generator=g)
    intensity = 0.7
    save_file(net, os.path.join(folder, "network.safetensors"))
    save_file(lora, os.path.join(folder, "adapter.safetensors"))
    save_file({"voice": voice, "letters": letters.float(), "numbers": numbers.float(), "intensity": torch.tensor([intensity]), "scale": torch.tensor([ALPHA / RANK])}, os.path.join(folder, "case.safetensors"))

    net = {k: v.double() for k, v in net.items()}
    lora = {k: v.double().requires_grad_() for k, v in lora.items()}
    said = torch.cat([torch.tensor([START]), numbers])
    x = torch.cat([
        voice.double(),
        # (0.7 as 32 bits hold it)
        torch.tensor([[intensity]], dtype=torch.float32).double() @ net["cond_enc.emotion_adv_fc.weight"].T,
        net["text_emb.weight"][letters] + net["text_pos_emb.emb.weight"][:len(letters)],
        net["speech_emb.weight"][said] + net["speech_pos_emb.emb.weight"][:len(said)],
    ])
    scores = run(net, lora, x)[-len(said):] @ net["speech_head.weight"].T
    loss = torch.nn.functional.cross_entropy(scores, torch.cat([numbers, torch.tensor([STOP])]))
    loss.backward()
    wanted = {k: v.grad.float() for k, v in lora.items()}
    wanted["loss"] = loss.detach().float().reshape(1)
    save_file(wanted, os.path.join(folder, "wanted.safetensors"))
    print(f"loss {loss.item():.6f}, {len(lora)} gradients, in {folder}")
    if len(sys.argv) > 2:
        sys.exit(subprocess.run([sys.argv[2], folder]).returncode)


main()
