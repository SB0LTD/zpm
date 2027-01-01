"""models.py ENGINE MODEL.gguf: asks a model the same on the processor and on
the chip. The likeliest token each time; two ways of calculating may choose
differently where two tokens are as good as alike, so what counts is that both
answers are right and begin alike."""
import glob, json, os, platform, struct, subprocess, sys, tempfile, threading, time, zlib

LONG = "The lighthouse stands on a rock in the north. Its keeper is called Edda, and her cat is called Bosun. " + "".join(f"On day {i} the wind came from the {['north', 'east', 'south', 'west'][i % 4]} and {i * 3 % 17} ships went by. " for i in range(1, 60))
ASKED = [("What is the capital of France? Answer in one word.", "paris", 12), ("Write the numbers from 1 to 20, separated by commas.", "14, 15, 16", 80), (LONG + "\n\nWhat is the name of the keeper's cat? Answer in one word.", "bosun", 12)]


def picture():
    """A PNG: the left half red, the right half blue."""
    part = lambda kind, body: struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))
    rows = (b"\0" + bytes([230, 20, 20]) * 224 + bytes([20, 20, 230]) * 224) * 448
    path = os.path.join(tempfile.mkdtemp(), "halves.png")
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + part(b"IHDR", struct.pack(">IIBBBBB", 448, 448, 8, 2, 0, 0, 0)) + part(b"IDAT", zlib.compress(rows)) + part(b"IEND", b""))
    return path


class Engine:
    def __init__(s, *args):
        s.p = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        s.said = []
        threading.Thread(target=lambda: s.said.extend(s.p.stderr), daemon=True).start()
        threading.Timer(240, s.p.kill).start()
        e = {"ev": "loading"}
        while e["ev"] == "loading":
            e = s.next()
        s.ready = e

    def next(s):
        line = s.p.stdout.readline()
        if not line:
            time.sleep(0.5)
            return {"ev": "error", "message": "it ended: " + "".join(s.said[-12:])}
        return json.loads(line)

    def ask(s, words, most):
        s.p.stdin.write(json.dumps({"op": "generate", "id": 1, "messages": [{"role": "user", "content": words}], "max_tokens": most, "thinking": False}) + "\n")
        s.p.stdin.flush()
        text = ""
        while True:
            e = s.next()
            if e["ev"] == "delta":
                text += e["text"]
            if e["ev"] in ("done", "error", "failed"):
                return text, e


def main(engine, model):
    bad, seen, asked = 0, {}, list(ASKED)
    if glob.glob(os.path.join(os.path.dirname(model), "mmproj*.gguf")):
        asked.append(([{"type": "image", "path": picture()}, {"type": "text", "text": "Which two colors are in this picture? Name only the colors."}], "red", 20))
    # (without an Apple chip only the processor computes)
    for where, more in (("processor", ["--card", "0", "--card-layers", "0"]), ("chip", []))[:1 if platform.machine() == "x86_64" else 2]:
        e = Engine(engine, "--model", model, "--context", "4096", *more)
        if e.ready["ev"] != "ready":
            print(f"FAIL {os.path.basename(model)} on the {where}: {e.ready}")
            bad = 1
            continue
        r = e.ready
        print(f"== {os.path.basename(model)} on the {where}: {r.get('card_layers')} of {r.get('layers')} layers on {r.get('card') or 'no card'}, loaded in {r.get('load_ms')} ms")
        if where == "chip" and not r.get("card_layers"):
            print("FAIL the chip was not used:", r.get("notes"), "".join(e.said[-8:]))
            bad = 1
        for i, (words, want, most) in enumerate(asked):
            text, last = e.ask(words, most)
            good = want in text.lower()
            bad |= not good
            seen[where, i] = text
            n, m = last.get("prompt_tokens", 0) - last.get("reused_tokens", 0), last.get("output_tokens", 0)
            print(f"  {'ok  ' if good else 'FAIL'} {text[:110]!r}  prompt {n} tokens at {n * 1000 / max(1, last.get('prefill_ms', 0)):.0f}/s, answer {m} at {m * 1000 / max(1, last.get('decode_ms', 0)):.0f}/s", "" if last["ev"] == "done" else last)
        e.p.kill()
    for i in range(len(asked) if ("chip", 0) in seen else 0):
        a, b = seen.get(("processor", i)), seen.get(("chip", i))
        if a != b:
            print(f"  question {i + 1} differs: {a!r} / {b!r}")
    return bad


sys.exit(main(*sys.argv[1:]))
