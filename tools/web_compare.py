"""Shows pages of our own in our web engine and in Edge and tells where they differ.

    python web_compare.py web_shot.exe OUT PAGE_OR_FOLDER [...] [--size 800x600] [--off 1.5] [--edge msedge.exe]

Only files of this computer are taken. Edge runs without a window, with a new
profile in OUT/edge-profile that is deleted at the end, and reaches no other
computer; the profile of the user is never touched. For each page OUT gets
NAME.png: ours, Edge's, and what differs (red). Two measures: elements whose
rectangle is more than --off pixels away, and the share of blocks of 8 x 8
pixels that look different (letters are drawn a little differently, so a few
per cent are usual on pages full of text).
"""
import argparse, json, os, re, shutil, struct, subprocess, sys, zlib
from pathlib import Path

a = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
a.add_argument("exe"); a.add_argument("out"); a.add_argument("page", nargs="+")
a.add_argument("--size", default="800x600"); a.add_argument("--off", type=float, default=1.5)
a.add_argument("--edge", default=r"C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe")
o = a.parse_args()
W, H = map(int, o.size.split("x"))
out = Path(o.out).resolve(); out.mkdir(parents=True, exist_ok=True)
profile = out / "edge-profile"
if profile.exists(): sys.exit(f"{profile} is there already: another run, or one that was cut off. Delete it first.")
pages = []
for p in map(Path, o.page):
    if "://" in str(p) or not p.exists(): sys.exit(f"{p} is not a file or folder here")
    pages += sorted(p.glob("*.html")) if p.is_dir() else [p]

# Both write down where each element lies. The first element of the list is the window.
probe = """<script>addEventListener('load',()=>setTimeout(()=>{const l=[['window',0,0,innerWidth,innerHeight]];
for(const n of document.body.querySelectorAll('*')){if(/^(script|style|template|noscript|br|option|source|title|meta|link)$/i.test(n.localName)||n.ownerSVGElement)continue;
let p='',q=n;while(q&&q!==document.body){let k=1,s=q;while(s=s.previousElementSibling)if(s.localName===q.localName)k++;p=q.localName+(q.id?'#'+q.id:'')+(k>1?':'+k:'')+(p?' > '+p:'');q=q.parentElement}
const r=n.getBoundingClientRect();l.push([p,r.x,r.y,r.width,r.height])}
const s=JSON.stringify(l).replace(/</g,'\\\\u003c');if(navigator.userAgent.includes('Edg/')){const d=document.createElement('script');d.type='text/plain';d.id='rectangles-of-all';d.textContent=s;document.head.appendChild(d)}else console.log('RECTANGLES '+s)},300))</script>"""

def edge(page, w, h, *more):
    r = subprocess.run([o.edge, "--headless=new", f"--user-data-dir={profile}", f"--window-size={w},{h}", "--force-device-scale-factor=1", "--hide-scrollbars",
        "--force-prefers-reduced-motion", "--disable-gpu", "--no-first-run", "--no-default-browser-check", "--disable-sync", "--disable-extensions",
        "--disable-component-update", "--disable-background-networking", "--host-resolver-rules=MAP * ~NOTFOUND", "--virtual-time-budget=1500", *more, page.as_uri()],
        capture_output=True, timeout=90)
    return r.stdout.decode("utf8", "replace")
def rectangles(dom):
    m = re.search(r'<script[^>]*id="rectangles-of-all"[^>]*>(.*?)</script>', dom, re.S)
    if not m: raise RuntimeError("Edge gave no rectangles")
    return json.loads(m[1])

def png(path):
    """Rows of a picture with 8 bits a colour, as RGB bytes."""
    b, i, data = Path(path).read_bytes(), 8, b""
    while i < len(b):
        n, kind = struct.unpack(">I4s", b[i:i + 8]); c = b[i + 8:i + 8 + n]; i += 12 + n
        if kind == b"IHDR": w, h, depth, color, _, _, lace = struct.unpack(">IIBBBBB", c)
        if kind == b"IDAT": data += c
    if depth != 8 or color not in (2, 6) or lace: raise RuntimeError(f"{path}: a kind of PNG that is not read here")
    k, raw, rows = 3 if color == 2 else 4, zlib.decompress(data), []
    was = bytearray(w * k)
    for y in range(h):
        f, r = raw[y * (w * k + 1)], bytearray(raw[y * (w * k + 1) + 1:(y + 1) * (w * k + 1)])
        if f == 1:
            for x in range(k, len(r)): r[x] = (r[x] + r[x - k]) & 255
        elif f == 2:
            for x in range(len(r)): r[x] = (r[x] + was[x]) & 255
        elif f == 3:
            for x in range(len(r)): r[x] = (r[x] + ((r[x - k] if x >= k else 0) + was[x] >> 1)) & 255
        elif f == 4:
            for x in range(len(r)):
                l, u, c = (r[x - k] if x >= k else 0), was[x], (was[x - k] if x >= k else 0)
                e = l + u - c; pl, pu, pc = abs(e - l), abs(e - u), abs(e - c)
                r[x] = (r[x] + (l if pl <= pu and pl <= pc else u if pu <= pc else c)) & 255
        was = r
        if k == 4:
            t = bytearray(w * 3)
            for j in range(3): t[j::3] = r[j::4]
            rows.append(t)
        else: rows.append(r)
    return rows
def write(path, rows):
    def part(k, c): return struct.pack(">I", len(c)) + k + c + struct.pack(">I", zlib.crc32(k + c))
    Path(path).write_bytes(b"\x89PNG\r\n\x1a\n" + part(b"IHDR", struct.pack(">IIBBBBB", len(rows[0]) // 3, len(rows), 8, 2, 0, 0, 0)) + part(b"IDAT", zlib.compress(b"".join(b"\0" + bytes(r) for r in rows))) + part(b"IEND", b""))

def differs(x, y):
    """A picture of what differs, and the share of blocks that do."""
    w, h = min(len(x[0]), len(y[0])) // 3, min(len(x), len(y))
    to, bad, n = [bytearray(255 - (255 - v) // 5 for v in x[i][:w * 3]) for i in range(h)], 0, 0
    for by in range(0, h - 7, 8):
        for bx in range(0, w - 7, 8):
            n += 1
            # The mean of a block: letters that are a little fatter are not a fault.
            if max(abs(sum(sum(x[r][bx * 3 + c:bx * 3 + 24 + c:3]) - sum(y[r][bx * 3 + c:bx * 3 + 24 + c:3]) for r in range(by, by + 8))) for c in range(3)) < 64 * 18: continue
            bad += 1
            for r in range(by, by + 8): to[r][bx * 3:bx * 3 + 24] = b"\xff\x50\x50" * 8
    return to, bad / max(1, n)

def compare(page):
    made = out / (page.stem + ".tmp.html")
    made.write_bytes(page.read_bytes() + probe.encode())
    ours_png, edge_png = out / (page.stem + ".ours.png"), out / (page.stem + ".edge.png")
    try:
        r = subprocess.run([o.exe, str(made), str(ours_png), str(W), str(H), "1500"], capture_output=True, timeout=120)
        said = r.stdout.decode("utf8", "replace").splitlines()
        if r.returncode: raise RuntimeError(f"our engine ended with {r.returncode}: {r.stderr.decode('utf8', 'replace')[:300]}")
        l = [s[11:] for s in said if s.startswith("RECTANGLES ")]
        if not l: raise RuntimeError("ours gave no rectangles: " + " | ".join(said)[:300])
        ours = json.loads(l[0])
        # The window of Edge may be larger than the page in it.
        w, h = W, H
        for _ in range(3):
            theirs = rectangles(edge(made, w, h, "--dump-dom"))
            if theirs[0][3:] == [W, H]: break
            w, h = w + W - theirs[0][3], h + H - theirs[0][4]
        else: raise RuntimeError(f"the window of Edge does not get {W} x {H}")
        edge(made, w, h, f"--screenshot={edge_png}")
        if not edge_png.exists(): raise RuntimeError("Edge gave no picture")
        x, y = png(ours_png), [r[:W * 3] for r in png(edge_png)[:H]]
        red, share = differs(x, y)
        gap = b"\x80\x80\x80" * 8
        write(out / (page.stem + ".png"), [bytes(p) + gap + bytes(q) + gap + bytes(z) for p, q, z in zip(x, y, red)])
        mine, away = {e[0]: e[1:] for e in ours[1:]}, []
        for name, *t in theirs[1:]:
            m = mine.get(name)
            if m is None: away.append((1e9, f"{name}: not there in ours"))
            else:
                d = max(abs(p - q) for p, q in zip(m, t))
                if d > o.off: away.append((d, f"{name}: ours {' '.join(f'{v:.1f}' for v in m)}, Edge {' '.join(f'{v:.1f}' for v in t)}"))
        lost = len(mine.keys() - {e[0] for e in theirs})
        return share, len(theirs) - 1, away, lost, [s for s in said if not s.startswith("RECTANGLES ")]
    finally:
        for f in (made, ours_png, edge_png): f.unlink(missing_ok=True)

rows, broken = [], 0
try:
    for p in pages:
        try: share, n, away, lost, said = compare(p.resolve())
        except (RuntimeError, subprocess.TimeoutExpired, ValueError) as e: print(f"{p.name}: {e}", flush=True); broken += 1; continue
        rows.append((share, p.name, len(away), n))
        print(f"{p.name}: {100 * share:.1f}% looks different, {len(away)} of {n} elements lie elsewhere" + (f", {lost} only in ours" if lost else ""), flush=True)
        # In the order of the page: the first one often moves all others.
        for _, s in away[:8]: print("   ", s)
        for s in said[:5]: print("    console:", s[:200])
finally:
    shutil.rmtree(profile, ignore_errors=True)
    if profile.exists(): print(f"Could not delete {profile}")
print("\nWorst first")
for share, name, n, all_ in sorted(rows, reverse=True): print(f"  {100 * share:5.1f}%  {n:4} of {all_:4}  {name}")
if broken: print(f"{broken} pages could not be compared"); sys.exit(1)
