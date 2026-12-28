"""Numbers to compare the speech with feelings with, from its makers' networks:

    python tools/feelings_reference.py MODEL_FOLDER OUT_FOLDER --zac CLONE

MODEL_FOLDER holds model.safetensors, tokenizer.json, config.json and
processor_config.json of Zyphra/ZONOS3-Mini and
zac-1-decoder-keep2_plain.safetensors of Zyphra/ZAC-1 (both Apache-2.0).
CLONE is a clone of github.com/Zyphra/ZAC-1 (MIT). It needs PyTorch and
transformers with zonos3_mini: 5.28, or its main branch before that
(pip install git+https://github.com/huggingface/transformers). All on the
processor, in 32 bits; about 5 GB of memory and a few minutes.

Then: feelings_check MODEL_FOLDER OUT_FOLDER"""
import argparse, os, sys
import numpy as np
import torch

p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
p.add_argument("model"); p.add_argument("out"); p.add_argument("--zac", required=True)
a = p.parse_args()
os.makedirs(a.out, exist_ok=True)
torch.manual_seed(5)
random = np.random.default_rng(5)

def save(name, x):
    x = np.ascontiguousarray(x, np.float32)
    assert np.isfinite(x).all(), name
    x.tofile(os.path.join(a.out, name + ".f32"))
    print(name, x.shape, "length %.4f" % float(np.sqrt((x.astype(np.float64) ** 2).sum())), flush=True)

# What the letters become, marks at both ends included.
from tokenizers import Tokenizer
words = Tokenizer.from_file(os.path.join(a.model, "tokenizer.json"))
texts = ["Hello there, how are you today?", "It's 3:45 p.m., and we've 1,250 guests!", "  Two  blanks,\ttabs  and more  ", "Ich freue mich, dass du da bist. Größe!",
         "¿Qué pasa? ¡Vámonos!", "שלום לכולם, היום יום יפה.", "مرحبا بكم جميعا", "今天天气很好，我们出去走走吧。", "こんにちは、元気ですか。", "안녕하세요, 반갑습니다.", "नमस्ते, आप कैसे हैं?", "Привет, как дела?", "Cafe\u0301 [laugh] 😀 done"]
with open(os.path.join(a.out, "in_texts.txt"), "w", encoding="utf8", newline="\n") as f: f.write("\n".join(texts))
for i, text in enumerate(texts): save(f"letters_{i}", words.encode(text).ids)

from transformers import Zonos3MiniForConditionalGeneration, Zonos3MiniFeatureExtractor
model = Zonos3MiniForConditionalGeneration.from_pretrained(a.model, dtype=torch.float32, attn_implementation="eager").eval()
c = model.config

# A voice: tones that move, with noise, three seconds at 16 kHz.
t = np.arange(48_000) / 16_000
hz = 140 + 30 * np.sin(2 * np.pi * 0.8 * t)
turn = 2 * np.pi * np.cumsum(hz) / 16_000
low = sum(np.sin(k * turn) / k for k in range(1, 20)) * (0.55 + 0.45 * np.sin(2 * np.pi * 3 * t)) * 0.1 + 0.003 * random.standard_normal(len(t))
low = low.astype(np.float32)
save("in_low", low)
with torch.no_grad():
    x = Zonos3MiniFeatureExtractor()._extract_fbank_features(torch.from_numpy(low)[None])
    x = x - x.mean(1, keepdim=True)
    save("rows", x[0])
    who = model.model.get_speaker_embeddings(x).speaker_embeddings
save("likeness", who[0])

# The network: what fits after a sentence, and after rows that follow.
ids = words.encode("The river was quiet that morning.").ids
save("in_ids", ids)
books = c.num_codebooks
quiet = np.array([[c.silence_frame[b] if b <= r else c.audio_stream_bos_id for b in range(books)] for r in range(3)])
follows = random.integers(0, 4096, (4, books))
save("in_follows", follows)
line = [c.speaker_token_id, 8208, 8219, 8250] + ids + [c.audio_token_id] * 7
rows = np.concatenate([quiet, follows])
# (the rows before the sound have no sound: as a prompt from the makers' processor is made)
with torch.no_grad():
    y = model(input_ids=torch.tensor([line]), audio_input_ids=torch.from_numpy(rows)[None].long(), speaker_embeddings=who, use_cache=False).logits[0]
for i in range(5): save(f"next_{i}", y[len(line) - 5 + i].reshape(-1))

# Codes to sound: those of a ready voice if it is there, else any.
file = os.path.join(a.model, "voices", "Savannah.safetensors")
if os.path.exists(file):
    from safetensors.numpy import load_file
    codes = load_file(file)["codes"][:40].astype(np.int64)
else: codes = random.integers(0, 4096, (40, books))
save("in_codes", codes)
sys.path.insert(0, a.zac)
from zac import load_decoder
decoder = load_decoder("keep2_plain", device="cpu", checkpoint=os.path.join(a.model, "zac-1-decoder-keep2_plain.safetensors"))
with torch.no_grad(): save("sound", decoder.decode(codes))
