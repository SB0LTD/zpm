"""What transformers makes of Qwen3.5 with pictures, for train_eyes_check.sig:

    python train_eyes_reference.py OUT [MODEL]

Without MODEL a tiny model of random weights is made, in OUT/model. Two
pictures and some words go through it with random adapters on every matrix that
can have one, there and back. OUT/adapter gets the adapters as PEFT writes
them, OUT/reference/model.safetensors the inputs, what each stage gave
("stage. ...") and the gradients of the adapters ("grad. ...").

Needs torch, transformers (from 5.3) and safetensors; no card, no network.
"""
import json, math, os, sys
import torch
import torch.nn.functional as F
from safetensors.torch import save_file
from transformers import Qwen3_5Config, Qwen3_5ForConditionalGeneration

RANK, ALPHA = 4, 6.0
WORDS = ("q_proj k_proj v_proj o_proj gate_proj up_proj down_proj "
         "in_proj_qkv in_proj_z in_proj_a in_proj_b out_proj").split()
EYES = "qkv proj linear_fc1 linear_fc2".split()


def tiny():
    text = dict(vocab_size=64, hidden_size=64, intermediate_size=96, num_hidden_layers=4, num_attention_heads=4,
                num_key_value_heads=2, head_dim=32, linear_num_key_heads=2, linear_key_head_dim=16,
                linear_num_value_heads=4, linear_value_head_dim=16, linear_conv_kernel_dim=4, rms_norm_eps=1e-6,
                max_position_embeddings=4096, tie_word_embeddings=True,
                layer_types=["linear_attention", "full_attention", "linear_attention", "full_attention"],
                rope_parameters=dict(rope_type="default", rope_theta=10000.0, partial_rotary_factor=0.25,
                                     mrope_section=[2, 1, 1], mrope_interleaved=True))
    eyes = dict(depth=3, hidden_size=48, intermediate_size=80, num_heads=3, out_hidden_size=64, patch_size=16,
                num_position_embeddings=36)
    config = Qwen3_5Config(text_config=text, vision_config=eyes, image_token_id=60, video_token_id=59,
                           vision_start_token_id=61, vision_end_token_id=62, tie_word_embeddings=True)
    config._attn_implementation = "eager"
    model = Qwen3_5ForConditionalGeneration(config).float()
    with torch.no_grad():
        for name, p in model.named_parameters():
            if name.endswith(("A_log", "dt_bias")):
                p.add_(torch.randn_like(p) * 0.1)
            elif "conv1d" in name:
                p.normal_(0, 0.5)
            elif "norm" in name or p.dim() == 1:
                p.add_(torch.randn_like(p) * 0.1)
            else:
                p.normal_(0, 1 / math.sqrt(p[0].numel()))
    return model


def picture(high, wide, side):
    """Dots by chance, and as the model takes them: squares by fours."""
    dots = torch.randint(0, 256, (high * side, wide * side, 3)).float()
    x = (dots / 127.5 - 1).permute(2, 0, 1)
    x = x.reshape(3, high // 2, 2, side, wide // 2, 2, side).permute(1, 4, 2, 5, 0, 3, 6)
    x = x.reshape(high * wide, 3, 1, side, side).expand(-1, -1, 2, -1, -1)
    return dots, x.reshape(high * wide, -1)


def main():
    out = sys.argv[1]
    for part in ("model", "adapter", "reference"):
        os.makedirs(os.path.join(out, part), exist_ok=True)
    torch.manual_seed(7)
    if len(sys.argv) > 2:
        model = Qwen3_5ForConditionalGeneration.from_pretrained(sys.argv[2], dtype=torch.float32,
                                                               attn_implementation="eager", local_files_only=True)
    else:
        model = tiny()
        own = {k: v.contiguous().clone() for k, v in model.state_dict().items() if k != "lm_head.weight"}
        assert "model.language_model.embed_tokens.weight" in own, list(own)[:5]
        save_file(own, os.path.join(out, "model", "model.safetensors"))
        config = model.config.to_dict()
        # As the published files have it.
        config["model_type"] = "qwen3_5"
        config["text_config"]["model_type"] = "qwen3_5_text"
        json.dump(config, open(os.path.join(out, "model", "config.json"), "w"), indent=1)
    model.eval()
    c = model.config
    side = c.vision_config.patch_size
    keep = {}

    # Adapters by hand, so that nothing but transformers is asked.
    adapters = {}
    for p in model.parameters():
        p.requires_grad_(False)
    for name, module in model.named_modules():
        end = name.split(".")[-1]
        words = ".language_model.layers." in name and end in WORDS
        eyes = ".visual.blocks." in name and end in EYES
        if not isinstance(module, torch.nn.Linear) or not (words or eyes):
            continue
        a = (torch.randn(RANK, module.in_features) / math.sqrt(module.in_features)).requires_grad_()
        b = (torch.randn(module.out_features, RANK) * 0.1 / math.sqrt(RANK)).requires_grad_()
        adapters[f"base_model.model.{name}.lora_A.weight"] = a
        adapters[f"base_model.model.{name}.lora_B.weight"] = b
        module.forward = (lambda x, m=module, a=a, b=b:
                          F.linear(x, m.weight, m.bias) + F.linear(F.linear(x, a), b) * (ALPHA / RANK))
    print(f"{len(adapters)} matrices of adapters")
    # 8 in a layer with a state, 7 with attention, 4 in a block of the eyes.
    layers = c.text_config.layer_types
    assert len(adapters) == 2 * (sum(8 if x == "linear_attention" else 7 for x in layers) + 4 * c.vision_config.depth)
    json.dump({"peft_type": "LORA", "r": RANK, "lora_alpha": ALPHA, "bias": "none", "base_model_name_or_path": "model",
               "target_modules": WORDS + EYES}, open(os.path.join(out, "adapter", "adapter_config.json"), "w"))
    save_file({k: v.detach().contiguous().clone() for k, v in adapters.items()},
              os.path.join(out, "adapter", "adapter_model.safetensors"))

    # Words, a picture of 2 by 3 tokens, words, one of 3 by 2, more words.
    grids = [(4, 6), (6, 4)]
    most = min(c.text_config.vocab_size, c.image_token_id, c.vision_start_token_id, c.video_token_id)
    tokens, places = [], []
    for grid, before in zip(grids, (5, 9)):
        tokens += torch.randint(0, most, (before,)).tolist() + [c.vision_start_token_id]
        places.append(len(tokens))
        tokens += [c.image_token_id] * (grid[0] * grid[1] // 4) + [c.vision_end_token_id]
    tokens += torch.randint(0, most, (50,)).tolist()
    ids = torch.tensor([tokens])
    targets = torch.full((len(tokens),), -1)
    for i in range(len(tokens) - 1):
        if tokens[i + 1] < most and i % 3 != 0:
            targets[i] = tokens[i + 1]
    pictures = [picture(h, w, side) for h, w in grids]
    for i, (dots, _) in enumerate(pictures):
        keep[f"dots.{i}"] = dots
    keep["tokens"] = ids[0].float()
    keep["targets"] = targets.float()
    keep["pictures"] = torch.tensor([[at, h, w] for at, (h, w) in zip(places, grids)]).float()

    def keeper(name):
        def hook(_, __, given):
            keep[f"stage.{name}"] = (given[0] if isinstance(given, tuple) else given).detach().reshape(
                -1, (given[0] if isinstance(given, tuple) else given).shape[-1])
        return hook

    hooks = [b.register_forward_hook(keeper(f"eyes.{i}")) for i, b in enumerate(model.model.visual.blocks)]
    hooks += [model.model.visual.merger.register_forward_hook(keeper("eyes.out"))]
    hooks += [b.register_forward_hook(keeper(f"layer.{i}")) for i, b in enumerate(model.model.language_model.layers)]
    grid = torch.tensor([[1, h, w] for h, w in grids])
    kinds = (ids == c.image_token_id).int()
    place, _ = model.model.get_rope_index(ids, kinds, image_grid_thw=grid)
    keep["stage.places"] = place[:, 0].T.float()
    logits = model(input_ids=ids, pixel_values=torch.cat([x for _, x in pictures]), image_grid_thw=grid,
                   mm_token_type_ids=kinds, attention_mask=torch.ones_like(ids), use_cache=False).logits[0]
    chosen = targets >= 0
    loss = F.cross_entropy(logits[chosen], targets[chosen], reduction="sum")
    loss.backward()
    keep["stage.loss"] = loss.detach().reshape(1)
    for name, p in adapters.items():
        assert p.grad is not None and p.grad.abs().sum() > 0, name
        keep[f"grad.{name}"] = p.grad
    save_file({k: v.detach().float().contiguous().clone() for k, v in keep.items()},
              os.path.join(out, "reference", "model.safetensors"))
    print(f"{len(tokens)} tokens, loss {loss.item():.6f} over {int(chosen.sum())} words")


main()
