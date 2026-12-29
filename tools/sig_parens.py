"""Adds the parentheses that Sig 0.7 asks for and changes nothing else.

    python tools/sig_parens.py SIG-0.7.EXE FOLDER-OR-FILE ...   [--dry]

`sig fmt --upgrade` knows where they belong (the meaning stays that of 0.6),
but it also formats every file anew. This runs it on a copy and takes over only
the parentheses, so the result has small differences and is good for 0.6 too."""
import os, re, subprocess, sys, tempfile

def merge(old, new):
    out, i, j, added = [], 0, 0, 0
    while True:
        gap = i
        while i < len(old) and old[i].isspace(): i += 1
        while j < len(new) and new[j].isspace(): j += 1
        a, b = old[i:i + 1], new[j:j + 1]
        if a == b and a:
            out.append(old[gap:i + 1]); i += 1; j += 1
        elif not a and not b:
            out.append(old[gap:]); return "".join(out), added
        elif b == ")": out.append(")"); j += 1; i = gap; added += 1
        elif b == "(": out.append(old[gap:i] + "("); j += 1; added += 1
        elif b == ",": j += 1; i = gap      # (a comma of the format)
        elif a == ",": out.append(old[gap:i + 1]); i += 1
        elif old.startswith("packed", i) and new.startswith("bitpack", j): out.append(old[gap:i + 6]); i += 6; j += 7
        else: raise ValueError(f"line {old.count(chr(10), 0, i) + 1}: {old[i:i + 30]!r} is not {new[j:j + 30]!r}")

def main():
    dry = "--dry" in sys.argv; a = [x for x in sys.argv[1:] if x != "--dry"]; sig, places = a[0], a[1:]
    files = []
    for p in places:
        files += [p] if os.path.isfile(p) else [os.path.join(d, f) for d, _, fs in os.walk(p) for f in fs if f.endswith(".sig")]
    bad = [f for f in files if subprocess.run([sig, "ast-check", f], capture_output=True).returncode]
    total = failed = 0
    with tempfile.TemporaryDirectory() as t:
        for n, f in enumerate(bad):
            # (names it would replace as well are hidden from it)
            read = lambda p: open(p, encoding="utf8", newline="").read()
            c = os.path.join(t, f"{n}.sig"); hidden = re.sub(r"@(enumFromInt|intFromEnum|ptrCast|constCast|alignCast|volatileCast)\b", r"parens7_\1", read(f)).replace('@"type"', "parens7_quoted_type")
            open(c, "w", encoding="utf8", newline="").write(hidden)
            subprocess.run([sig, "fmt", "--upgrade", c], capture_output=True)
            try: text, added = merge(hidden, read(c))
            except ValueError as e: print(f"{f}: {e}"); failed += 1; continue
            text = re.sub(r"\bparens7_(\w+)\b", r"@\1", text.replace("parens7_quoted_type", '@"type"'))
            open(c, "w", encoding="utf8", newline="").write(text)
            r = subprocess.run([sig, "ast-check", c], capture_output=True, text=True)
            if r.returncode: print(f"{f}: still refused: {(r.stderr or r.stdout).splitlines()[0][-160:]}"); failed += 1; continue
            total += added
            if not dry: open(f, "w", encoding="utf8", newline="").write(text)
    print(f"{len(files)} files, {len(bad)} refused before, {failed} still, {total // 2} pairs of parentheses added"); sys.exit(bool(failed))
if __name__ == "__main__": main()
