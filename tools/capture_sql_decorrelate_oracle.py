"""Record native PostgreSQL fingerprints for tests/test_sql_decorrelate.sig.

Runs the contract's setup statements and each case's query in a PostgreSQL
database and rewrites every case's `.native = .{ count, sum, sum of
squares }` with the bag fingerprint PostgreSQL computes for it (the same
wrapper the contract runs in the engine). Run from the repository root:

    python3 tools/capture_sql_decorrelate_oracle.py --psql psql -h HOST -p PORT -d DB

The database must be empty of the tables a, b, d, e and m; the tool drops
them when it is done.
"""
from pathlib import Path
import argparse
import re
import subprocess
import sys

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--check", action="store_true", help="compare instead of rewriting")
parser.add_argument("--psql", nargs=argparse.REMAINDER, default=["psql"])
args = parser.parse_args()

path = Path("tests/test_sql_decorrelate.sig")
source = path.read_text(encoding="utf-8")


def unquote(text):
    return text.replace('\\"', '"').replace("\\\\", "\\")


setup_block = re.search(r"const setup = \[_\]\[\]const u8\{(.*?)\n\};", source, re.S)
setup = [unquote(m) for m in re.findall(r'^\s*"((?:[^"\\]|\\.)*)",\s*$', setup_block.group(1), re.M)]
case = re.compile(r'\.name = "([^"]+)"(.*?)\.query = "((?:[^"\\]|\\.)*)"(.*?)\.native = \.\{ (-?\d+), (-?\d+), (-?\d+) \}')
cases = [(m.group(1), unquote(m.group(3)), m) for m in case.finditer(source)]
if len(setup) < 5 or len(cases) < 10:
    sys.exit("could not read the contract's setup and cases")


def psql(text):
    done = subprocess.run(args.psql + ["-X", "-qAt", "-v", "ON_ERROR_STOP=1"], input=text, text=True, capture_output=True)
    if done.returncode != 0:
        sys.exit(done.stderr.strip() + "\n" + text[-400:])
    return done.stdout


wrapper = (
    "SELECT count(*), coalesce(sum(h), 0), coalesce(sum(h * h % 1000003), 0) FROM "
    "(SELECT coalesce(x, -1)::bigint * 4096 + coalesce(y, -1) AS h FROM ({}) AS q(x, y)) z;"
)
script = "".join(statement + ";\n" for statement in setup)
script += "".join(wrapper.format(query) + "\n" for _, query, _ in cases)
script += "DROP TABLE a, b, d, e, m;\n"
version = psql("SHOW server_version;").split()[0]
lines = [line for line in psql(script).splitlines() if line.count("|") == 2]
if len(lines) != len(cases):
    sys.exit("expected {} fingerprints, PostgreSQL returned {}".format(len(cases), len(lines)))

changed = 0
pieces = []
last = 0
for (name, _, match), line in zip(cases, lines):
    native = [int(float(field)) for field in line.split("|")]
    recorded = [int(match.group(5)), int(match.group(6)), int(match.group(7))]
    if native != recorded:
        changed += 1
        if args.check:
            print("{}: recorded {} native {}".format(name, recorded, native))
    pieces.append(source[last:match.start(5)])
    pieces.append("{}, {}, {}".format(*native))
    last = match.end(7)
pieces.append(source[last:])
if args.check:
    print("PostgreSQL {}: {} cases, {} differ".format(version, len(cases), changed))
    sys.exit(1 if changed else 0)
path.write_text("".join(pieces), encoding="utf-8", newline="\n")
print("PostgreSQL {}: {} cases recorded, {} changed".format(version, len(cases), changed))
