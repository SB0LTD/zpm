"""Recordings with feelings for feelings_tool.sig: makes some, and lists them.

    python tools/feelings_list.py make MADE_FOLDER --engine sound_engine.exe [--models FOLDER]
    python tools/feelings_list.py list OUT.tsv [--made MADE_FOLDER] [--emozionalmente FOLDER] [--subesco FOLDER] [--thorsten FOLDER]

`make` lets sound_engine and its model VoxCPM2 (Apache-2.0) speak: first a
recording without feeling of each of 24 described voices, then each voice,
copied from that, with three sentences for each of the eight feelings and
eight without. Nothing of anybody's voice is in them. No collection with a
free licence that we found has calm or melancholic speech, so without these
those two have no direction. It needs the graphics card. What is there
already is not made again, so it can be stopped and go on later.

`list` writes "speaker, feeling, file" with tabs between. The collections, as
they lie unpacked (licences read at these places on 2026-12-28):
  Emozionalmente  CC BY 4.0, Catania, Wilke, Garzotto: 431 Italians,
                  https://zenodo.org/records/12616095
  SUBESCO         CC BY 4.0, Sultana et al.: 20 Bangla actors,
                  https://zenodo.org/records/4526477
  Thorsten-Voice  CC0, Thorsten Mueller: one German, 2021.06 emotional,
                  https://zenodo.org/records/5525023
CC BY asks to name them where the result is given away: SOUND.md does.

Only Python's own library is used."""
import argparse, csv, json, os, re, subprocess, sys

FEELINGS = {
    "happy": ("happy, delighted, laughing with joy", ["We did it, we really did it!", "This is the best day I have had in years.", "Come in, come in, I am so glad to see you!"]),
    "angry": ("angry, furious, shouting", ["I told you to leave my things alone!", "This is the last time you lie to me.", "Get out, and do not come back!"]),
    "sad": ("sad, crying, with a broken voice", ["He is gone, and he will not come back.", "I lost everything that mattered to me.", "Please, do not leave me here alone."]),
    "afraid": ("afraid, terrified, trembling", ["Somebody is in the house, I can hear him.", "Please, do not turn off the light.", "We have to run, it is right behind us!"]),
    "disgusted": ("disgusted, repelled, sickened", ["That smell makes me sick, take it away.", "There is something crawling in my food.", "How can anybody live in this filth?"]),
    "melancholic": ("melancholic, wistful, pensive, softly longing", ["The old house has been empty for years now.", "I still think of the summers by the lake.", "Another autumn, and nobody walks here any more."]),
    "surprised": ("surprised, astonished, gasping", ["You are getting married? Since when?", "I can not believe that this really works!", "Wait, that was you all the time?"]),
    "calm": ("calm, relaxed, soothing, slow and gentle", ["Breathe in slowly, and let it all go.", "There is no hurry, we have the whole evening.", "Everything is all right, you can rest now."]),
}
PLAIN = "neutral, matter-of-fact, without any emotion"
LEAD = "The meeting begins at ten, in the large room on the second floor. Please bring the papers from last week, and a pen."
VOICES = [f"A {a} {p}, {how}" for p, hows in (
    ("woman", ("clear voice", "low, warm voice", "bright, high voice", "slightly rough voice")),
    ("man", ("clear voice", "deep, full voice", "light, high voice", "slightly rough voice"))) for how in hows for a in ("young", "middle-aged", "old")]
assert len(VOICES) == 24

def make(folder, program, models):
    folder = os.path.abspath(folder)
    engine = subprocess.Popen([program] + (["--models", models] if models else []), stdin=subprocess.PIPE, stdout=subprocess.PIPE, encoding="utf8")
    n = 0
    def run(name, text, style, voice_file=""):
        nonlocal n
        n += 1
        out = os.path.join(folder, name)
        file = os.path.join(out, "speech.wav")
        if os.path.exists(file): return
        os.makedirs(out, exist_ok=True)
        r = {"op": "run", "id": n, "task": "speech", "model": "voxcpm2", "out": out, "prompt": text, "seed": n, "options": {"style": style}}
        if voice_file: r["voice_file"], r["options"]["copy"] = voice_file, "By instruction"
        engine.stdin.write(json.dumps(r) + "\n")
        engine.stdin.flush()
        # (one at a time: the engine refuses a second)
        for line in engine.stdout:
            e = json.loads(line)
            if e["ev"] == "error": sys.exit(f"{name}: {e.get('message')}")
            if e["ev"] == "done": break
        else: sys.exit("the engine ended")
        print(name, flush=True)
    try:
        for v, about in enumerate(VOICES):
            run(f"voice{v:02}-lead", LEAD, about + ", " + PLAIN)
            lead = os.path.join(folder, f"voice{v:02}-lead", "speech.wav")
            for feeling, (style, texts) in FEELINGS.items():
                for i, text in enumerate(texts): run(f"voice{v:02}-{feeling}-{i}", text, style, lead)
            # (one sentence of each feeling's, so that no words belong to none)
            for i, (_, texts) in enumerate(FEELINGS.values()): run(f"voice{v:02}-neutral-{i}", texts[v % 3], PLAIN, lead)
        engine.stdin.write('{"op":"quit"}\n')
        engine.stdin.close()
        engine.wait()
    finally: engine.kill()

def listed(a):
    rows = []
    if a.made:
        for name in sorted(os.listdir(a.made)):
            m = re.fullmatch(r"(voice\d\d)-([a-z]+)-\d", name)
            file = os.path.join(a.made, name, "speech.wav")
            if m and os.path.exists(file): rows.append(("made-" + m[1], m[2], file))
    if a.emozionalmente:
        names = {"anger": "angry", "disgust": "disgusted", "fear": "afraid", "joy": "happy", "sadness": "sad", "surprise": "surprised", "neutrality": "neutral", "neutral": "neutral"}
        with open(os.path.join(a.emozionalmente, "metadata", "samples.csv"), encoding="utf8") as f:
            for r in csv.DictReader(f): rows.append(("emo-" + r["actor"][:16], names[r["emotion_expressed"]], os.path.join(a.emozionalmente, "audio", r["file_name"])))
    if a.subesco:
        names = {"ANGRY": "angry", "ANGER": "angry", "DISGUST": "disgusted", "FEAR": "afraid", "HAPPY": "happy", "HAPPINESS": "happy", "SAD": "sad", "SADNESS": "sad", "SURPRISE": "surprised", "NEUTRAL": "neutral"}
        for at, _, files in os.walk(a.subesco):
            for file in sorted(files):
                m = re.fullmatch(r"([FM]_\d+)_.*_([A-Z]+)_\d+\.wav", file)
                if m: rows.append(("subesco-" + m[1], names[m[2]], os.path.join(at, file)))
    if a.thorsten:
        names = {"amused": "happy", "angry": "angry", "disgusted": "disgusted", "surprised": "surprised", "neutral": "neutral"}
        for at, _, files in os.walk(a.thorsten):
            feeling = names.get(os.path.basename(at).lower())
            if feeling: rows += [("thorsten", feeling, os.path.join(at, file)) for file in sorted(files) if file.endswith(".wav")]
    with open(a.out, "w", encoding="utf8", newline="\n") as f:
        for r in rows: f.write("\t".join(r) + "\n")
    kinds = {}
    for speaker, feeling, _ in rows: kinds.setdefault(feeling, [0, set()]); kinds[feeling][0] += 1; kinds[feeling][1].add(speaker)
    for k, (n, who) in sorted(kinds.items()): print(f"{k}: {n} recordings of {len(who)} speakers")
    missing = {*FEELINGS, "neutral"} - {*kinds}
    if missing: print("nothing with: " + ", ".join(sorted(missing)))

p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
s = p.add_subparsers(dest="what", required=True)
r = s.add_parser("make"); r.add_argument("folder"); r.add_argument("--engine", required=True); r.add_argument("--models", default="")
l = s.add_parser("list"); l.add_argument("out")
for x in ("made", "emozionalmente", "subesco", "thorsten"): l.add_argument("--" + x, default="")
a = p.parse_args()
if a.what == "make": make(a.folder, a.engine, a.models)
else: listed(a)
