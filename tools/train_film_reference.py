"""What a film model says, the loss, and the gradients of an adapter, by PyTorch:

    python tools/train_film_reference.py FOLDER [path/to/train_film_check.exe [--card]]

Writes a small made-up Wan into FOLDER, works out what one clip teaches an
adapter, and lets our program compare its own numbers with that. Some seconds;
needs torch, diffusers and safetensors, and downloads nothing. The model is
diffusers' own (WanTransformer3DModel, Apache License 2.0); the adapter is put
on its matrices here.
"""
import os, subprocess, sys
import torch
from diffusers import WanTransformer3DModel
from safetensors.torch import save_file

RANK, SCALE, DEEP, SIZE = 4, 1.5, 4, (3, 6, 8)
# Names of diffusers and those that a run gives.
PARTS = {
    "attn1.to_q": "self_attn.q", "attn1.to_k": "self_attn.k", "attn1.to_v": "self_attn.v", "attn1.to_out.0": "self_attn.o",
    "attn2.to_q": "cross_attn.q", "attn2.to_k": "cross_attn.k", "attn2.to_v": "cross_attn.v", "attn2.to_out.0": "cross_attn.o",
    "ffn.net.0.proj": "ffn.0", "ffn.net.2": "ffn.2",
}


def main():
    folder = sys.argv[1]
    os.makedirs(folder, exist_ok=True)
    torch.manual_seed(7)
    model = WanTransformer3DModel(patch_size=(1, 2, 2), num_attention_heads=2, attention_head_dim=128, in_channels=DEEP, out_channels=DEEP, text_dim=12, freq_dim=16,
                                  ffn_dim=320, num_layers=2, cross_attn_norm=True, qk_norm="rms_norm_across_heads", eps=1e-6, image_dim=None, added_kv_proj_dim=None)
    with torch.no_grad():
        for name, p in model.named_parameters():
            # Gains lie around 1; the rest is small enough for two layers.
            p.copy_(1 + 0.1 * torch.randn_like(p) if name.endswith(("norm_q.weight", "norm_k.weight", "norm2.weight")) else torch.randn_like(p) * 0.08)
    model.requires_grad_(False)
    save_file({k: v.contiguous() for k, v in model.state_dict().items()}, os.path.join(folder, "network.safetensors"))

    lora = {}

    def beside(a, b):
        return lambda _, args, y: y + SCALE * (args[0] @ a.T) @ b.T

    for i, block in enumerate(model.blocks):
        for theirs, ours in PARTS.items():
            m = block.get_submodule(theirs)
            at = f"diffusion_model.blocks.{i}.{ours}.lora_"
            a = lora[at + "A.weight"] = (torch.randn(RANK, m.in_features) * 0.05).requires_grad_()
            b = lora[at + "B.weight"] = (torch.randn(m.out_features, RANK) * 0.05).requires_grad_()
            m.register_forward_hook(beside(a, b))
    save_file({k: v.detach() for k, v in lora.items()}, os.path.join(folder, "adapter.safetensors"))

    clip, noise = torch.randn(*SIZE, DEEP), torch.randn(*SIZE, DEEP)
    # A caption of 9 pieces; Wan fills the rest up with zeros.
    words = torch.zeros(512, 12)
    words[:9] = torch.randn(9, 12)
    level = 0.7
    x = ((1 - level) * clip + level * noise).permute(3, 0, 1, 2)[None]
    says = model(hidden_states=x, timestep=torch.tensor([level * 1000]), encoder_hidden_states=words[None], return_dict=False)[0]
    says = says[0].permute(1, 2, 3, 0)
    # The way from the clip to the noise is what the model learns to say.
    loss = ((says - (noise - clip)) ** 2).mean()
    loss.backward()
    save_file({"size": torch.tensor([float(n) for n in SIZE]), "clip": clip, "noise": noise, "words": words, "level": torch.tensor([level]), "scale": torch.tensor([SCALE])}, os.path.join(folder, "case.safetensors"))
    wanted = {k: v.grad for k, v in lora.items()}
    wanted["says"] = says.detach().contiguous()
    wanted["loss"] = loss.detach().reshape(1)
    save_file(wanted, os.path.join(folder, "wanted.safetensors"))
    print(f"loss {loss.item():.6f}, {len(lora)} gradients, in {folder}")
    if len(sys.argv) > 2:
        sys.exit(subprocess.run([sys.argv[2], folder, *sys.argv[3:]]).returncode)


main()
