"""Rows with pictures as transformers and the model's own files make them, for
train_sights_check.sig:

    python train_sights_reference.py OUT MODEL

MODEL is a folder of Qwen3.5 with its picture part. OUT gets rows.jsonl and
its pictures, and in OUT/reference/model.safetensors for each row: the tokens,
what is learned, the size of each picture, its dots, the places on the three
axes, what the eyes make of it, and the loss.

Needs torch, transformers (from 5.3), safetensors and Pillow; no card, no
network. Takes about 8 GB of memory.
"""
import ast, base64, io, json, math, os, re, sys
import numpy as np
import torch
import torch.nn.functional as F
import transformers
from PIL import Image
from safetensors.torch import save_file
from transformers import AutoTokenizer, Qwen3_5ForConditionalGeneration

LEAST, MOST = 65536, 1024 * 1024  # dots; the model allows more than MOST


def its_resize():
    """transformers' own function, without the rest of its file, which needs torchvision."""
    path = os.path.join(os.path.dirname(transformers.__file__), "models", "qwen2_vl", "image_processing_qwen2_vl.py")
    text = open(path, encoding="utf8").read()
    own = next(x for x in ast.parse(text).body if isinstance(x, ast.FunctionDef) and x.name == "smart_resize")
    space = {"math": math}
    exec(compile(ast.Module([own], []), path, "exec"), space)
    return space["smart_resize"]


def picture(wide, high, seed):
    r = np.random.default_rng(seed)
    y, x = np.mgrid[0:high, 0:wide]
    a = np.stack([128 + 100 * np.sin(x / r.uniform(5, 60) + y / r.uniform(5, 60)) for _ in range(3)], -1)
    a[high // 4:high // 2, wide // 4:wide // 2] = r.integers(0, 256, 3)
    return (a + r.normal(0, 6, a.shape)).clip(0, 255).astype(np.uint8)


def main():
    out, folder = sys.argv[1:3]
    os.makedirs(os.path.join(out, "reference"), exist_ok=True)
    resize = its_resize()
    sizes = {"wide.png": (500, 200), "tall.png": (190, 640), "small.png": (60, 40), "large.png": (1500, 1100)}
    arrays, texts = {}, {}
    for i, (name, (w, h)) in enumerate(sizes.items()):
        arrays[name] = picture(w, h, i)
        b = io.BytesIO()
        Image.fromarray(arrays[name]).save(b, "PNG")
        open(os.path.join(out, name), "wb").write(b.getvalue())
        texts[name] = "data:image/png;base64," + base64.b64encode(b.getvalue()).decode()

    say = lambda role, content: dict(role=role, content=content)
    text = lambda s: dict(type="text", text=s)
    here = dict(type="image")
    # What is in our rows, and the same with the pictures in order for transformers.
    rows = [
        (dict(messages=[say("user", [dict(type="image", image="wide.png"), text("What is this?")]), say("assistant", "Waves of colour, with a square.")]),
         [say("user", [here, text("What is this?")]), say("assistant", "Waves of colour, with a square.")], ["wide.png"]),
        (dict(images=["small.png"], messages=[say("system", "Answer in one word."), say("user", "Large or small?"), say("assistant", "Small.")]),
         [say("system", "Answer in one word."), say("user", [here, text("Large or small?")]), say("assistant", "Small.")], ["small.png"]),
        (dict(messages=[say("user", [text("Compare "), dict(type="image_url", image_url=dict(url=texts["tall.png"])), text(" and "), dict(type="image", image=dict(bytes=None, path="wide.png")), text(".")]),
                        say("assistant", "The first is tall, the second is wide."), say("user", "Which is higher?"), say("assistant", "The first one.")]),
         [say("user", [text("Compare "), here, text(" and "), here, text(".")]), say("assistant", "The first is tall, the second is wide."),
          say("user", "Which is higher?"), say("assistant", "The first one.")], ["tall.png", "wide.png"]),
        (dict(messages=[say("user", "No picture here."), say("assistant", "Then I say only this.")]),
         [say("user", "No picture here."), say("assistant", "Then I say only this.")], []),
        (dict(images=["large.png"], messages=[say("user", [text("Describe it: "), here]), say("assistant", "It is large.")]),
         [say("user", [text("Describe it: "), here]), say("assistant", "It is large.")], ["large.png"]),
    ]
    with open(os.path.join(out, "rows.jsonl"), "w", newline="\n") as f:
        for own, _, _ in rows:
            f.write(json.dumps(own) + "\n")

    words = AutoTokenizer.from_pretrained(folder, local_files_only=True)
    model = Qwen3_5ForConditionalGeneration.from_pretrained(folder, dtype=torch.float32, attn_implementation="eager", local_files_only=True).eval()
    side, pad = model.config.vision_config.patch_size, model.config.image_token_id
    keep = {"rows": torch.tensor([len(rows)])}
    for i, (_, messages, names) in enumerate(rows):
        grids, squares = [], []
        for k, name in enumerate(names):
            a = torch.from_numpy(arrays[name]).permute(2, 0, 1)[None]
            h, w = resize(a.shape[2], a.shape[3], factor=2 * side, min_pixels=LEAST, max_pixels=MOST)
            # What torchvision calls for this kind of numbers.
            a = F.interpolate(a, size=(h, w), mode="bicubic", antialias=True, align_corners=False)[0]
            keep[f"dots.{i}.{k}"] = a.permute(1, 2, 0)
            gh, gw = h // side, w // side
            grids.append((1, gh, gw))
            x = (a.float() / 255 - 0.5) / 0.5
            x = x.reshape(3, gh // 2, 2, side, gw // 2, 2, side).permute(1, 4, 2, 5, 0, 3, 6)
            squares.append(x.reshape(gh * gw, 3, 1, side, side).expand(-1, -1, 2, -1, -1).reshape(gh * gw, -1))
        line = words.apply_chat_template(messages, tokenize=False)
        assert line.count("<|image_pad|>") == len(names)
        counts = iter([h * w // 4 for _, h, w in grids])
        line = re.sub(re.escape("<|image_pad|>"), lambda _: "<|image_pad|>" * next(counts), line)
        got = words(line, return_offsets_mapping=True, add_special_tokens=False)
        ids = torch.tensor([got["input_ids"]])
        # The answers and the sign that ends each.
        spans = [m.span(1) for m in re.finditer(r"<\|im_start\|>assistant\n(?:<think>\n\n</think>\n\n)?(.*?<\|im_end\|>)", line, re.S)]
        assert len(spans) == sum(m["role"] == "assistant" for m in messages)
        learned = torch.tensor([any(a < e and s < b for a, b in spans) for s, e in got["offset_mapping"]])
        targets = torch.full_like(ids[0], -1)
        targets[:-1][learned[1:]] = ids[0, 1:][learned[1:]]
        kinds = (ids == pad).int()
        more = {}
        if names:
            grid = torch.tensor(grids)
            more = dict(pixel_values=torch.cat(squares), image_grid_thw=grid, mm_token_type_ids=kinds)
            place, _ = model.model.get_rope_index(ids, kinds, image_grid_thw=grid)
            keep[f"places.{i}"] = place[:, 0].T
            at = [j for j in range(ids.shape[1]) if ids[0, j] == pad and ids[0, j - 1] != pad]
            keep[f"pictures.{i}"] = torch.tensor([[j, h, w] for j, (_, h, w) in zip(at, grids)])
        with torch.no_grad():
            if names:
                seen = model.model.get_image_features(more["pixel_values"], more["image_grid_thw"]).pooler_output
                for k, v in enumerate(seen):
                    keep[f"seen.{i}.{k}"] = v
            logits = model(input_ids=ids, attention_mask=torch.ones_like(ids), use_cache=False, **more).logits[0]
        chosen = targets >= 0
        loss = F.cross_entropy(logits[chosen], targets[chosen], reduction="sum")
        keep[f"tokens.{i}"], keep[f"targets.{i}"], keep[f"loss.{i}"] = ids[0], targets, loss.reshape(1)
        print(f"row {i}: {ids.shape[1]} tokens, {int(chosen.sum())} learned, pictures {grids}, loss {loss.item():.4f}", flush=True)
    save_file({k: v.detach().float().contiguous().clone() for k, v in keep.items()}, os.path.join(out, "reference", "model.safetensors"))
    print(f"{len(keep)} things to compare")


main()
