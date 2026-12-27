"""Runs test262 on our JavaScript engine and counts.

    python js_test262.py js_test262.exe SUITE [part ...] [--workers N] [--save FILE] [--against FILE]

SUITE: a folder that has test262 in it (test/ and harness/). Nothing is
fetched. Parts: folders or files under SUITE/test, usual: language built-ins
annexB. --save writes down what fails; --against tells what is new since then,
and ends with 1 if something that passed fails now.
"""
import argparse, collections, os, queue, re, subprocess, sys, tempfile, threading

a = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
a.add_argument("exe"); a.add_argument("suite"); a.add_argument("part", nargs="*")
a.add_argument("--workers", type=int, default=max(1, (os.cpu_count() or 2) // 2))
a.add_argument("--save"); a.add_argument("--against")
o = a.parse_args()
exe, suite = os.path.abspath(o.exe), os.path.abspath(o.suite).replace("\\", "/")
if not os.path.isfile(suite + "/harness/assert.js"): sys.exit(f"{suite} has no harness/assert.js: it is not test262")
root = suite + "/test/"

def files():
    for p in o.part or ["language", "built-ins", "annexB"]:
        if os.path.isfile(root + p): yield root + p; continue
        if not os.path.isdir(root + p): sys.exit(f"The suite has no test/{p}")
        for d, dirs, names in os.walk(root + p):
            dirs.sort()
            for n in sorted(names):
                if n.endswith(".js") and "_FIXTURE" not in n: yield (d + "/" + n).replace("\\", "/")

def items(head, key):
    """[a, b] on the line of the key, or a list below it."""
    m = re.search(rf"^{key}:[ \t]*\[([^\]]*)\]", head, re.M)
    if m: return [x.strip() for x in m[1].replace("\n", " ").split(",") if x.strip()]
    m = re.search(rf"^{key}:[ \t]*\n((?:[ \t]*-[^\n]*\n?)+)", head, re.M)
    return [x.strip()[1:].strip() for x in m[1].strip().split("\n")] if m else []

tests, features, left_out = [], {}, 0
for path in files():
    text = open(path, encoding="utf8", errors="replace", newline="").read()
    head = (re.search(r"/\*---(.*?)---\*/", text, re.S) or ["", ""])[1].replace("\r\n", "\n").replace("\r", "\n")
    flags = items(head, "flags")
    # Our threads never wait for each other.
    if "CanBlockIsTrue" in flags: left_out += 1; continue
    bad = re.search(r"^negative:[ \t]*\n((?:[ \t]+[^\n]*\n?)+)", head, re.M)
    part = lambda k: (re.search(rf"{k}:[ \t]*(\w+)", bad[1]) or ["", ""])[1] if bad else ""
    if "module" in flags: hows = ["module"]
    elif "raw" in flags or "noStrict" in flags: hows = ["sloppy"]
    elif "onlyStrict" in flags: hows = ["strict"]
    else: hows = ["sloppy", "strict"]
    for h in hows:
        name = path[len(root):] + " " + h
        features[name] = items(head, "features")
        tests.append((name, "\t".join([path, h, "async" * ("async" in flags), "raw" * ("raw" in flags), ",".join(items(head, "includes")), part("phase"), part("type")])))
if not tests: sys.exit("No tests there")

results, work, lock = {}, queue.Queue(), threading.Lock()
size = 100
for i in range(0, len(tests), size): work.put(tests[i:i + size])

def run(chunk, folder):
    """One process for many tests; after a crash another one goes on."""
    lst = os.path.join(folder, f"{threading.get_ident()}.txt")
    with open(lst, "w", encoding="utf8", newline="") as f: f.write("\n".join(l for _, l in chunk))
    at = 0
    while at < len(chunk):
        p = subprocess.Popen([exe, suite, lst, str(at)], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        said, errors = queue.Queue(), []
        def out(p=p, said=said):
            for l in p.stdout: said.put(l)
            said.put(None)
        def err(p=p, errors=errors): errors.append(p.stderr.read())
        ts = [threading.Thread(target=f, daemon=True) for f in (out, err)]
        for t in ts: t.start()
        why = "crash"
        while at < len(chunk):
            try: l = said.get(timeout=40)
            except queue.Empty: why = "hangs"; break
            if l is None: break
            n, how, words = l.decode("utf8", "replace").rstrip("\r\n").split("\t", 2)
            results[chunk[int(n)][0]] = "" if how == "pass" else words or "?"
            at = int(n) + 1
        if at < len(chunk):
            p.kill()
            ts[1].join(5)
            e = (errors[0] if errors else b"").decode("utf8", "replace").strip().split("\n")[0]
            results[chunk[at][0]] = f"{why}: {e}"[:400]
            at += 1
        p.wait()

def worker(folder):
    while True:
        try: c = work.get_nowait()
        except queue.Empty: return
        try: run(c, folder)
        except Exception as e:
            for n, _ in c: results.setdefault(n, f"runner: {e}")
        with lock: print(f"\r{len(results)} of {len(tests)}", end="", file=sys.stderr, flush=True)

with tempfile.TemporaryDirectory() as folder:
    ts = [threading.Thread(target=worker, args=(folder,)) for _ in range(o.workers)]
    for t in ts: t.start()
    for t in ts: t.join()
print(file=sys.stderr)

def table(title, groups, only_bad=False, most=60):
    print(f"\n{title}")
    rows = sorted(groups.items(), key=lambda x: (-x[1][1], x[0])) if only_bad else sorted(groups.items())
    for k, (good, bad) in [r for r in rows if r[1][1] or not only_bad][:most]:
        print(f"  {good:6} of {good + bad:6}  {100 * good / (good + bad):5.1f}%  {k}")

folders, by_feature, whys = (collections.defaultdict(lambda: [0, 0]) for _ in range(3))
for name, why in results.items():
    i = 1 if why else 0
    folders["/".join(name.split("/")[:2]) if name.count("/") > 1 else name.split("/")[0]][i] += 1
    for f in features[name]: by_feature[f][i] += 1
failed = {n: w for n, w in sorted(results.items()) if w}
table("By folder", folders, most=1000)
table("By feature, most failures first", by_feature, True)
print("\nWhy, most frequent first")
for w, n in collections.Counter(re.sub(r"[«'\"‘][^'\"»’]*[»'\"’]|\d+", "_", w)[:140] for w in failed.values()).most_common(40): print(f"  {n:6}  {w}")
crashes = [n for n, w in failed.items() if w.startswith(("crash", "hangs"))]
if crashes: print("\nCrashes and hangs"); [print(f"  {n}: {failed[n]}") for n in crashes[:100]]
good = len(results) - len(failed)
print(f"\n{good} of {len(results)} pass ({100 * good / len(results):.2f}%); {len(crashes)} crash or hang; {left_out} files left out (they need threads that wait)")
if o.save:
    with open(o.save, "w", encoding="utf8", newline="\n") as f: f.writelines(f"{n}\t{w}\n" for n, w in failed.items())
if o.against:
    was = {l.split("\t")[0] for l in open(o.against, encoding="utf8") if l.strip()}
    new, gone = [n for n in failed if n not in was], [n for n in was if n in results and n not in failed]
    print(f"Since {o.against}: {len(gone)} pass now, {len(new)} are new failures")
    for n in new[:200]: print(f"  {n}: {failed[n]}")
    sys.exit(bool(new))
