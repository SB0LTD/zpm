"""media.py BIN MODELS OUT [fetch] [write] PART...: real models of sound and pictures in their engines. Parts: speech
(a text is spoken, then another model writes down what it hears), parts (a voice is taken out of a mix), looks (what is
in front, and where the thing is that the words name), paint (a picture from words), film (a clip from words). The pictures are compared with
those of an NVIDIA card (media.json, which `write` makes): the same noise has to give the same picture."""
import difflib, json, math, os, re, struct, subprocess, sys, threading, time, urllib.request, wave, zlib
import numpy as np

here = os.path.dirname(os.path.abspath(__file__)); src = os.path.join(here, "..", "..", "src")
bin_, models, out = map(os.path.abspath, sys.argv[1:4]); flags = sys.argv[4:]
exe = ".exe" if os.name == "nt" else ""
HUB = {
    "chatterbox": ("ResembleAI/chatterbox", ["t3_cfg.safetensors", "tokenizer.json", "s3gen.safetensors", "ve.safetensors", "conds.pt"]),
    "whisper-small": ("ggerganov/whisper.cpp", ["ggml-small.bin"]),
    "mini-bs-roformer": ("HiDolen/Mini-BS-RoFormer-18M", ["model.safetensors"]),
    "clipseg-rd64-refined": ("CIDAS/clipseg-rd64-refined", ["model.safetensors", "merges.txt"]),
    "birefnet": ("ZhengPeng7/BiRefNet", ["model.safetensors"]),
    "wan2.1-t2v-1.3b": ("", ["samuelchristlie/Wan2.1-T2V-1.3B-GGUF:Wan2.1-T2V-1.3B-Q8_0.gguf>transformer.gguf", "Comfy-Org/Wan_2.1_ComfyUI_repackaged:split_files/vae/wan_2.1_vae.safetensors>vae.safetensors", "Wan-AI/Wan2.1-VACE-1.3B-diffusers:vae/config.json>vae.json"]),
    "wan2.2-ti2v-5b": ("", ["city96/umt5-xxl-encoder-gguf:umt5-xxl-encoder-Q6_K.gguf>text_encoder.gguf", "google/umt5-xxl:spiece.model>spiece.model"]),
    "sdxl-base-1.0": ("stabilityai/stable-diffusion-xl-base-1.0", ["sd_xl_base_1.0_0.9vae.safetensors", "tokenizer/merges.txt"]),
}
NEEDS = {"speech": ["chatterbox", "whisper-small"], "parts": ["chatterbox", "mini-bs-roformer"], "looks": ["clipseg-rd64-refined", "birefnet"], "paint": ["sdxl-base-1.0"], "film": ["wan2.1-t2v-1.3b", "wan2.2-ti2v-5b"]}


def fetch(name):
    repo, files = HUB[name]
    for f in files:
        # MAKER/NAME:FILE>AS, or only FILE of `repo`.
        if ":" in f: repo, f = f.split(":"); f, to = f.split(">")
        else: to = f
        to = os.path.join(models, name, *to.split("/")); os.makedirs(os.path.dirname(to), exist_ok=True)
        if not os.path.exists(to): subprocess.run(["curl", "-sfL", "--retry", "3", "-o", to, f"https://huggingface.co/{repo}/resolve/main/{f}"], check=True)


def manifest(program):
    """The description that the studio gives the engine, with the places of the models here."""
    where = {"image_engine": "image_gen/image_engine.media.json", "sound_engine": "sound/sound_engine.media.json", "video_engine": "video_gen/video_engine.media.json"}.get(program)
    if where:
        text = open(os.path.join(src, where), encoding="utf8").read().replace("C:\\\\Just-Things\\\\Projects\\\\Models\\\\", "@@")
        text = re.sub(r'"@@([^"]*)"', lambda m: json.dumps(os.path.join(models, *m[1].split("\\\\"))), text)
    else:
        text = json.dumps({"protocol": 1, "id": "sbai-speech", "name": "speech", "program": program + exe, "args": [], "models": [{"id": "whisper-small", "name": "Whisper small", "license": "MIT", "path": os.path.join(models, "whisper-small", "ggml-small.bin"), "memory_mb": 900, "tasks": ["transcribe"], "languages": ["en"], "timestamps": True}]})
    path = os.path.join(out, program + ".media.json"); open(path, "w", encoding="utf8").write(text)
    return path


class Engine:
    def __init__(s, program):
        s.p = subprocess.Popen([os.path.join(bin_, program + exe), "--manifest", manifest(program)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, encoding="utf8")
        s.said, s.n = [], 0
        threading.Thread(target=lambda: s.said.extend(s.p.stderr), daemon=True).start()
        s.over = threading.Timer(900, s.p.kill); s.over.daemon = True; s.over.start()

    def run(s, **what):
        s.n += 1; to = os.path.join(out, f"{what['task']}-{s.n}-{int(time.time() * 1000)}"); os.makedirs(to)
        s.p.stdin.write(json.dumps({"op": "run", "id": s.n, "out": to, **what}) + "\n"); s.p.stdin.flush()
        files, text, load, t = {}, [], 0, time.time()
        while True:
            line = s.p.stdout.readline()
            if not line: time.sleep(0.5); raise SystemExit(f"FAIL {what['task']}: it ended: " + "".join(s.said[-12:]))
            e = json.loads(line)
            if e["ev"] == "ready": load = e["load_ms"]
            elif e["ev"] == "text": text.append(e["text"])
            elif e["ev"] == "note": print("  note:", e["text"])
            elif e["ev"] == "result": files[e.get("name") or str(e.get("item", 1))] = e["path"]
            elif e["ev"] == "error": raise SystemExit(f"FAIL {what['task']}: {e} " + "".join(s.said[-12:]))
            elif e["ev"] == "done":
                print(f"  {what['task']} {what['model']}: {time.time() - t:.1f} s, {load / 1000:.1f} of them to load")
                return files, " ".join(text)


def sound(path):
    with wave.open(path) as w:
        x = np.frombuffer(w.readframes(w.getnframes()), "<i2").astype(np.float64) / 32768
        return x.reshape(-1, w.getnchannels()).mean(1), w.getframerate()


def write_sound(path, x, rate):
    with wave.open(path, "w") as w: w.setnchannels(1); w.setsampwidth(2); w.setframerate(rate); w.writeframes((np.clip(x, -1, 1) * 32767).astype("<i2").tobytes())


def read_png(path):
    b = open(path, "rb").read(); at, body, kind = 8, b"", None
    while at < len(b):
        n, tag = struct.unpack(">I4s", b[at:at + 8]); part = b[at + 8:at + 8 + n]; at += 12 + n
        if tag == b"IHDR": w, h, depth, kind = struct.unpack(">IIBB", part[:10])
        if tag == b"IDAT": body += part
    ch = {0: 1, 2: 3, 4: 2, 6: 4}[kind]; raw = np.frombuffer(zlib.decompress(body), np.uint8).reshape(h, 1 + w * ch); x = np.zeros((h, w * ch), np.int32)
    for y in range(h):
        line, f = raw[y, 1:].astype(np.int32), raw[y, 0]; up = x[y - 1] if y else np.zeros(w * ch, np.int32)
        if f in (0, 2): x[y] = (line + (up if f else 0)) & 255; continue
        for c in range(ch):
            left = corner = 0
            for i in range(c, w * ch, ch):
                u = up[i]
                if f == 1: p = left
                elif f == 3: p = (left + u) >> 1
                else:
                    q = left + u - corner; a, b_, c_ = abs(q - left), abs(q - u), abs(q - corner); p = left if a <= b_ and a <= c_ else u if b_ <= c_ else corner
                left = (line[i] + p) & 255; corner = u; x[y, i] = left
    return x.reshape(h, w, ch)


def write_png(path, x):
    part = lambda kind, body: struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))
    h, w, _ = x.shape
    open(path, "wb").write(b"\x89PNG\r\n\x1a\n" + part(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) + part(b"IDAT", zlib.compress(b"".join(b"\0" + r.astype(np.uint8).tobytes() for r in x))) + part(b"IEND", b""))


def small(x, n=16):
    h, w = x.shape[:2]; return x[:h // n * n, :w // n * n].reshape(n, h // n, n, w // n, -1).mean((1, 3)).round(1)


bad, known_path = 0, os.path.join(here, "media.json")
known = json.load(open(known_path)) if os.path.exists(known_path) else {}


def same(name, x, most):
    global bad
    if "write" in flags: known[name] = x.tolist(); json.dump(known, open(known_path, "w"), separators=(",", ":")); return print("  written:", name)
    d = np.abs(x - np.array(known[name])); good = d.mean() <= most; bad |= not good
    print(f"  {'ok  ' if good else 'FAIL'} {name}: off by {d.mean():.2f} of 255 in the mean, {d.max():.1f} at most")


def check(name, good, words):
    global bad; bad |= not good; print(f"  {'ok  ' if good else 'FAIL'} {name}: {words}")


TEXT = "The old lighthouse stands on a rock in the north, and seven ships went by this morning."


def voice():
    path = os.path.join(out, "voice.wav")
    if not os.path.exists(path):
        e = Engine("sound_engine"); files, _ = e.run(task="speech", model="chatterbox", prompt=TEXT, seed=7); e.p.kill()
        os.replace(next(iter(files.values())), path)
    return path


def speech():
    path = voice(); x, rate = sound(path)
    e = Engine("speech_engine"); _, heard = e.run(task="transcribe", model="whisper-small", source=path, language="en"); e.p.kill()
    plain = lambda t: re.sub(r"[^a-z0-9 ]", "", t.lower().replace("7", "seven")).split()
    r = difflib.SequenceMatcher(None, plain(TEXT), plain(heard)).ratio()
    check("what is heard is what was said", r > 0.85, f"{heard.strip()!r}, {len(x) / rate:.1f} s of sound, {r:.2f}")


def parts():
    x, rate = sound(voice()); t = np.arange(len(x)) / rate
    beat = 0.25 * np.sin(2 * np.pi * 55 * t) * np.exp(-(t % 0.5) * 6) + 0.1 * np.sin(2 * np.pi * 110 * t)
    mix = os.path.join(out, "mix.wav"); write_sound(mix, 0.6 * x + beat, rate)
    e = Engine("sound_engine"); files, _ = e.run(task="separate", model="mini-bs-roformer-four", source=mix, seed=1); e.p.kill()
    v, r2 = sound(files["vocals"]); y = np.interp(t, np.arange(len(v)) / r2, v)
    check("the voice out of the mix", (c := np.corrcoef(x, y)[0, 1]) > 0.9, f"{', '.join(files)}; alike {c:.3f}, {np.corrcoef(x, 0.6 * x + beat)[0, 1]:.3f} before")


def scene():
    """A red ball on a green field under a blue sky."""
    y, x = np.mgrid[0:512, 0:512]; p = np.where((y > 300)[..., None], [60, 150, 50], [110, 170, 235]).astype(float)
    d = np.hypot(x - 330, y - 290); ball = d < 95; light = 1 - np.hypot(x - 300, y - 250) / 260
    p[ball] = (np.array([225, 30, 25]) * light[..., None])[ball]
    path = os.path.join(out, "scene.png"); write_png(path, p.clip(0, 255)); return path


def looks():
    path = scene(); e = Engine("image_engine")
    files, _ = e.run(task="image", workflow="cutout", model="birefnet", source=path, width=512, height=512, seed=1, count=1)
    same("what is in front", small(read_png(files["1"])[..., 3:]), 3)
    files, _ = e.run(task="image", workflow="mask", model="clipseg-rd64-refined", prompt="red ball", source=path, width=512, height=512, seed=1, count=1)
    same("where the red ball is", small(read_png(files["1"])[..., :1]), 3); e.p.kill()


def paint():
    e = Engine("image_engine")
    files, _ = e.run(task="image", model="sdxl-base-1.0", prompt="a red lighthouse on a rock by the sea, photo", width=768, height=768, steps=14, guidance=6, seed=42, count=1)
    same("a picture from words", small(read_png(files["1"])[..., :3]), 8); e.p.kill()
    os.replace(files["1"], os.path.join(out, "painted.png"))


def film():
    e = Engine("video_engine")
    files, _ = e.run(task="video", model="wan2.1-t2v-1.3b", prompt="A red sailing boat crosses a calm blue bay from left to right, white clouds, sunny day, the camera stands still.", width=448, height=256, steps=12, guidance=6, seconds=2, fps=16, seed=42, count=1)
    e.p.kill(); folder = next(iter(files.values())); names = sorted(x for x in os.listdir(folder) if x.endswith(".png"))
    check("pictures of the clip", len(names) == 33, f"{len(names)}")
    for at in 0, 16, 32: same(f"picture {at + 1} of a clip from words", small(read_png(os.path.join(folder, names[at]))[..., :3], 8), 10)
    os.replace(os.path.join(folder, names[16]), os.path.join(out, "film.png"))


os.makedirs(out, exist_ok=True)
for part in [f for f in flags if f in NEEDS]:
    print("==", part, flush=True)
    if "fetch" in flags:
        for name in NEEDS[part]: fetch(name)
    try: {"speech": speech, "parts": parts, "looks": looks, "paint": paint, "film": film}[part]()
    except SystemExit as e: print(e); bad = 1
print("FAIL" if bad else "PASS"); sys.exit(bad)
