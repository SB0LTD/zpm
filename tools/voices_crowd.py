"""What the crowd of voices is like, for the voices that nobody has
(src/sound/voices/nobody.sig): the mean of many speakers' numbers and the
directions in which they differ most.

    python tools/voices_crowd.py VOICES_LIKE MODEL_FOLDER RECORDINGS WORK_FOLDER [--directions 96] [--write]

VOICES_LIKE is the program of src/sound/voices_like.sig, MODEL_FOLDER holds
s3gen.safetensors. RECORDINGS is a folder of LibriSpeech, unpacked: a folder
for each speaker, FLAC or WAV below it. dev-clean, dev-other, test-clean and
test-other (https://www.openslr.org/12, CC BY 4.0, 1.3 GB together) have 146
speakers; train-clean-100 has 251 more. It needs numpy, and ffmpeg on the PATH.

For each speaker the numbers of 6 recordings are made equally long and their
mean is taken. Out come the mean of all speakers and the directions of a
principal component analysis, each as long as the speakers' spread along it.
No speaker's own numbers are kept. --write puts the result into
src/sound/voices/crowd.f32; without it, it is only checked.

The check: voices drawn from it must be as unlike each other and as unlike the
real speakers as the real speakers are among themselves."""
import argparse, os, subprocess, sys
import numpy as np

p = argparse.ArgumentParser()
p.add_argument("program"); p.add_argument("models"); p.add_argument("recordings"); p.add_argument("work")
p.add_argument("--directions", type=int, default=96)
p.add_argument("--write", action="store_true")
a = p.parse_args()
each, values = 6, 192
os.makedirs(a.work, exist_ok=True)

speakers = {}
for folder, _, files in os.walk(a.recordings):
    sounds = [os.path.join(folder, f) for f in sorted(files) if f.lower().endswith((".flac", ".wav"))]
    # .../dev-clean/SPEAKER/CHAPTER/*.flac
    if sounds: speakers.setdefault(os.path.basename(os.path.dirname(folder)), []).extend(sounds)
print(len(speakers), "speakers")
if len(speakers) < 100: sys.exit("Too few speakers: the crowd would be these people.")
names, whose = [], []
for i, (who, sounds) in enumerate(sorted(speakers.items())):
    # (the longest ones of all chapters, so that ten seconds are full)
    for k, s in enumerate(sorted(sounds, key=os.path.getsize, reverse=True)[:each]):
        to = os.path.abspath(os.path.join(a.work, f"{i:04}-{k}.wav"))
        if not os.path.exists(to): subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", s, "-ac", "1", "-ar", "16000", "-t", "10", to], check=True)
        names.append(to); whose.append(i)
listed, got = os.path.join(a.work, "list.txt"), os.path.join(a.work, "numbers.f32")
open(listed, "w", encoding="utf-8").write("\n".join(names) + "\n")
subprocess.run([a.program, a.models, listed, got, "--card"], check=True)
x = np.fromfile(got, "<f4").reshape(-1, values).astype(np.float64)
assert len(x) == len(names) and np.isfinite(x).all()
print("length of a speaker's numbers: %.2f (a normal draw: %.2f); mean of all values %.3f, spread %.3f" % (np.linalg.norm(x, axis=1).mean(), values ** 0.5, x.mean(), x.std()))
x /= np.linalg.norm(x, axis=1, keepdims=True)
whose = np.array(whose)
same = [x[i] @ x[j] for i in range(len(x)) for j in range(i) if whose[i] == whose[j]]
people = np.stack([x[whose == i].mean(0) for i in range(len(speakers))])
people /= np.linalg.norm(people, axis=1, keepdims=True)
def pairs(y): return (y @ y.T)[np.triu_indices(len(y), 1)]
def line(name, y): print("%-34s mean %.3f, highest of a hundred %.3f, highest %.3f" % (name, np.mean(y), np.quantile(y, 0.99), np.max(y)))
line("one speaker, two recordings", same)
line("two speakers", pairs(people))
mean = people.mean(0)
_, s, ways = np.linalg.svd(people - mean, full_matrices=False)
n = min(a.directions, len(s) - 1)
print("%d directions hold %.1f%% of the spread" % (n, 100 * (s[:n] ** 2).sum() / (s ** 2).sum()))
ways = ways[:n] * (s[:n, None] / (len(people) - 1) ** 0.5)
drawn = mean + np.random.default_rng(1).standard_normal((1000, n)) @ ways
drawn /= np.linalg.norm(drawn, axis=1, keepdims=True)
line("two drawn voices", pairs(drawn))
line("a drawn voice and a real speaker", drawn @ people.T)
if np.quantile(drawn @ people.T, 0.99) > np.quantile(pairs(people), 0.99) + 0.02: sys.exit("The drawn voices come closer to real ones than real ones to each other.")
if a.write:
    to = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "src", "sound", "voices", "crowd.f32")
    np.concatenate([mean[None], ways]).astype("<f4").tofile(to)
    print("written:", os.path.normpath(to), os.path.getsize(to), "bytes")
