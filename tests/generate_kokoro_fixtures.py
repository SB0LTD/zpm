#!/usr/bin/env python3
"""Reference values for the Kokoro runner, from the published Python packages.

Test oracle only; nothing here ships. Needs torch, transformers, safetensors
and, for "words", spaCy with en_core_web_sm.

usage: generate_kokoro_fixtures.py words <misaki checkout> <spelling network folder> <sentences.txt> <words.tsv>
       generate_kokoro_fixtures.py speech <kokoro checkout> <config.json> <model.safetensors> <voices folder> <speech.safetensors>
"""
import json, sys, types


def words(misaki, network, sentences, out):
    import transformers
    sys.path.insert(0, misaki)
    load = transformers.BartForConditionalGeneration.from_pretrained
    transformers.BartForConditionalGeneration.from_pretrained = staticmethod(lambda name, **k: load(network, **k))
    from misaki import en
    speak = en.G2P()
    with open(out, "w", encoding="utf8", newline="\n") as file:
        for line in open(sentences, encoding="utf8"):
            if line.strip():
                file.write(f"{line.strip()}\t{speak(line.strip())[0].strip()}\n")


# Voice and phonemes of each phrase.
PHRASES = [
    ("af_heart", "h\u0259l\u02c8O! \u02ccIm \u0261\u02c8\u00e6l\u0259ksi, j\u028a\u0279 k\u0259mpj\u02c8uT\u0259\u0279."),
    ("am_michael", "\u02ccI \u0279\u02c8\u025bd \u00f0\u0259 b\u02c8\u028ak j\u02c8\u025bst\u0259\u0279d\u02ccA, \u00e6nd \u02ccI w\u026al \u0279\u02c8id \u026at \u0259\u0261\u02c8\u025bn."),
]


SEEDS = 32


def speech(checkout, config, model, voices, out):
    import numpy as np, torch
    from safetensors.torch import load_file, save_file
    from transformers import AlbertConfig
    # The package's __init__ wants more than the network does.
    package = types.ModuleType("kokoro")
    package.__path__ = [checkout + "/kokoro"]
    sys.modules["kokoro"] = package
    sys.modules.setdefault("loguru", types.SimpleNamespace(logger=types.SimpleNamespace(debug=lambda *a: None)))
    from kokoro.istftnet import Decoder
    from kokoro.modules import CustomAlbert, ProsodyPredictor, TextEncoder
    c = json.load(open(config, encoding="utf8"))
    d = c["hidden_dim"]
    parts = {
        "bert": CustomAlbert(AlbertConfig(vocab_size=c["n_token"], **c["plbert"])),
        "bert_encoder": torch.nn.Linear(768, d),
        "predictor": ProsodyPredictor(style_dim=c["style_dim"], d_hid=d, nlayers=c["n_layer"], max_dur=c["max_dur"], dropout=0),
        "text_encoder": TextEncoder(channels=d, kernel_size=c["text_encoder_kernel_size"], depth=c["n_layer"], n_symbols=c["n_token"]),
        "decoder": Decoder(dim_in=d, style_dim=c["style_dim"], dim_out=c["n_mels"], **c["istftnet"]),
    }
    weights = load_file(model)
    for name, part in parts.items():
        known = part.state_dict()
        state = {}
        for key, value in weights.items():
            if not key.startswith(name + "."):
                continue
            key = key[len(name) + 1:]
            if key not in known:
                key = key.replace("weight_g", "parametrizations.weight.original0").replace("weight_v", "parametrizations.weight.original1")
            state[key] = value.float()
        result = part.load_state_dict(state, strict=False)
        assert not result.unexpected_keys, result
        part.eval()
    kept = {}
    with torch.no_grad():
        for n, (voice, phonemes) in enumerate(PHRASES):
            ids = torch.tensor([[0, *(c["vocab"][p] for p in phonemes), 0]])
            rows = np.fromfile(f"{voices}/{voice}.bin", "<f4").reshape(510, 1, 256)
            style = torch.from_numpy(rows[len(phonemes) - 1].copy())
            length, mask = torch.tensor([ids.shape[1]]), torch.zeros(ids.shape, dtype=torch.bool)
            p = parts["predictor"]
            text = parts["bert_encoder"](parts["bert"](ids, attention_mask=(~mask).int())).transpose(1, 2)
            hidden = p.text_encoder(text, style[:, 128:], length, mask)
            raw = torch.sigmoid(p.duration_proj(p.lstm(hidden)[0])).sum(-1)
            frames = raw.round().clamp(min=1).long().squeeze(0)
            at = torch.repeat_interleave(torch.arange(ids.shape[1]), frames)
            pitch, loudness = p.F0Ntrain(hidden.transpose(1, 2)[:, :, at], style[:, 128:])
            sound = parts["text_encoder"](ids, length, mask)[:, :, at]
            runs = []
            for seed in range(SEEDS):
                torch.manual_seed(seed)
                audio = parts["decoder"](sound, pitch, loudness, style[:, :128]).squeeze()
                steps = torch.diff(audio, prepend=torch.zeros(1))
                runs.append(torch.stack([x.reshape(-1, 600).square().mean(1).sqrt() for x in (audio, steps)], 1))
            runs = torch.stack(runs)
            kept[f"{n}.tokens"] = ids.squeeze(0).int()
            kept[f"{n}.frames"] = frames.int()
            kept[f"{n}.pitch"] = pitch.squeeze(0).contiguous()
            # Loudness per frame, of the sound and of its slope (the treble):
            # the source has noise, so the mean and spread over seeds.
            kept[f"{n}.levels"] = runs.mean(0).contiguous()
            kept[f"{n}.spread"] = runs.std(0).contiguous()
    save_file(kept, out)


{"words": words, "speech": speech}[sys.argv[1]](*sys.argv[2:])
