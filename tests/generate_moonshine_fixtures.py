#!/usr/bin/env python3
"""Reference tensors for the Moonshine runner, from the transformers implementation.

Test oracle only; nothing here ships. Needs torch, transformers >= 5.27 and soundfile.
usage: generate_moonshine_fixtures.py <moonshine-streaming-tiny folder> <clip.flac> <output folder>
"""
import hashlib, json, math, pathlib, sys
import numpy as np, soundfile, torch
from safetensors.torch import save_file
from transformers.models.moonshine_streaming.configuration_moonshine_streaming import MoonshineStreamingConfig
from transformers.models.moonshine_streaming.modeling_moonshine_streaming import MoonshineStreamingForConditionalGeneration as Model

folder, clip, out = map(pathlib.Path, sys.argv[1:4])
out.mkdir(parents=True, exist_ok=True)


@torch.no_grad()
def reference(model, pcm, forced, step_stride, word_stride):
    """Every layer's output, seen through the final norm (and the output matrix)."""
    frames = (len(pcm) + 79) // 80 * 80
    x = np.zeros(frames, np.float32)
    x[: len(pcm)] = pcm.astype(np.float32) / 32768
    mask = np.zeros(frames, np.int64)
    mask[: len(pcm)] = 1
    x, mask = torch.from_numpy(x)[None], torch.from_numpy(mask)[None]
    limit = math.ceil(len(pcm) / 16000 * 6.5)
    tokens = model.generate(input_values=x, attention_mask=mask, max_new_tokens=limit, do_sample=False)[0].tolist()[1:]
    if 2 in tokens:
        tokens = tokens[: tokens.index(2)]
    encoder, decoder = model.model.encoder, model.model.decoder
    seen = []
    hooks = [encoder.embedder.register_forward_hook(lambda m, a, r: seen.append(r[0].clone()))]
    hooks += [layer.register_forward_hook(lambda m, a, r: seen.append(r.clone())) for layer in encoder.layers]
    encoded = encoder(x, attention_mask=mask)
    values = [encoder.final_norm(h)[0, ::step_stride].numpy() for h in seen]
    words = []
    hooks += [decoder.embed_tokens.register_forward_hook(lambda m, a, r: words.append(r.clone()))]
    hooks += [layer.register_forward_hook(lambda m, a, r: words.append(r.clone())) for layer in decoder.layers]
    decoder(input_ids=torch.tensor([[1] + forced(tokens)]), encoder_hidden_states=encoded.last_hidden_state.clone(), encoder_attention_mask=encoded.attention_mask)
    values += [model.proj_out(decoder.norm(h))[0, :, ::word_stride].numpy() for h in words]
    for hook in hooks:
        hook.remove()
    return tokens, np.concatenate([v.reshape(-1) for v in values]).astype("<f4")


def write(name, data):
    (out / name).write_bytes(data)


# A complete little model with random weights, so that the arithmetic is tested without the real one.
torch.manual_seed(20261225)
config = MoonshineStreamingConfig(
    encoder_config=dict(hidden_size=32, intermediate_size=64, num_hidden_layers=2, num_attention_heads=4, num_key_value_heads=4, head_dim=8,
                        max_position_embeddings=128, sliding_windows=[[6, 3], [4, 0]], hidden_act="gelu", attention_bias=False, sample_rate=16000, frame_ms=5.0),
    vocab_size=64, hidden_size=32, intermediate_size=64, num_hidden_layers=2, num_attention_heads=4, num_key_value_heads=4, head_dim=8,
    max_position_embeddings=128, hidden_act="silu", rope_parameters=dict(rope_type="default", rope_theta=10000.0, partial_rotary_factor=0.8),
    pad_token_id=0, bos_token_id=1, eos_token_id=2, tie_word_embeddings=False)
config._attn_implementation = "eager"
mini = Model(config).eval()
with torch.no_grad():
    for name, p in mini.named_parameters():
        if name.endswith("log_k"):
            continue
        if "gamma" in name:
            p.copy_(0.2 * torch.randn_like(p))
        elif "norm" in name:
            p.copy_(1 + 0.2 * torch.randn_like(p))
        elif "embed" in name or "pos_emb" in name or p.dim() == 1:
            p.copy_(0.5 * torch.randn_like(p))
        else:
            p.copy_(1.5 * torch.randn_like(p) / math.sqrt(p[0].numel()))
    mini.proj_out.weight = torch.nn.Parameter(mini.proj_out.weight.detach().clone())
    # An unlikely end token: the transcript then runs to its length limit.
    mini.proj_out.weight[2] = 0
save_file({k: v.contiguous() for k, v in mini.state_dict().items()}, out / "mini.safetensors")
t = np.arange(16000 + 333) / 16000
sound = 0.3 * np.sin(2 * np.pi * (200 + 900 * t) * t) * (1 + np.sin(2 * np.pi * 3 * t)) / 2 + 0.02 * np.random.default_rng(7).standard_normal(len(t))
sound = np.round(sound * 32767).astype("<i2")
tokens, values = reference(mini, sound, lambda _: [5, 9, 33, 60, 7, 7, 12, 41, 3, 20, 18, 55], 1, 1)
write("mini.pcm", sound.tobytes())
write("mini.tokens", np.array(tokens, "<u4").tobytes())
write("mini.ref", values.tobytes())

# The published model on one short clip, thinned out.
pcm, rate = soundfile.read(clip, dtype="int16")
assert rate == 16000 and pcm.ndim == 1
real = Model.from_pretrained(folder, attn_implementation="eager").eval()
tokens, values = reference(real, pcm, lambda all: all, 16, 256)
write("clip.pcm", pcm.astype("<i2").tobytes())
write("clip.tokens", np.array(tokens, "<u4").tobytes())
write("clip.ref", values.tobytes())
manifest = {
    "oracle": "transformers MoonshineStreamingForConditionalGeneration, eager attention, f32; tests/generate_moonshine_fixtures.py",
    "model": "huggingface.co/moonshine-ai/moonshine-streaming-tiny f8e9dfd8c562c257c151a907b7b7f2fe8ff8511a, MIT; not in the repository",
    "mini": "random weights and a synthetic sound, made by the script",
    "clip": f"LibriSpeech dev-clean {clip.stem}, V. Panayotov, G. Chen, D. Povey, S. Khudanpur, https://www.openslr.org/12, CC BY 4.0 (https://creativecommons.org/licenses/by/4.0/); decoded from FLAC to 16 bit samples, otherwise unchanged",
    "sha256": {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(out.iterdir()) if p.name != "manifest.json"},
}
(out / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8", newline="\n")
print(tokens, len(values))
