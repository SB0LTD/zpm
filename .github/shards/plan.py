"""The steps of one shard of ZPM's `sig build test`, from build.sig and measured times.

usage: python3 plan.py BUILD_SIG TIMES_TSV SHARD
SHARD is sql-K (of the N in SQL_SHARDS), rest, or all.

`sig build test` is the `test` aggregate: step groups (test-sql, test-db, ...)
and module tests added to it directly. A contract NAME is compiled and run
by its step run-NAME, so a shard that names run-NAME does for that contract
what the full build does. The contracts of test-sql are most of the compile
time in ReleaseSafe; they are dealt into SQL_SHARDS lists, longest first
into the lightest list, by the compile time each took in the measured run
(TIMES_TSV: name, seconds; a contract without a time gets the median).
`rest` is every other group of the aggregate and its direct tests. `all`
prints every name, for checking that the shards leave nothing out. The
output is one line per `sig build` invocation (the build runner refuses
more than 32 step names at once).
"""
import re
import statistics
import sys

SQL_SHARDS = 4

build_sig, times_tsv, shard = sys.argv[1], sys.argv[2], sys.argv[3]
text = open(build_sig, encoding='utf-8').read()
steps = dict(re.findall(r'const\s+(\w+)\s*=\s*try\s+ctx\.addStep\(\s*"([\w-]+)"', text))
aggregate = [var for var in re.findall(r'addDependency\(\s*test_all\s*,\s*(\w+)\s*\)', text)]
missing = [var for var in aggregate if var not in steps]
if missing:
    raise SystemExit(f'groups of the test aggregate without a named step: {missing}')
sql = re.findall(r'addContract\(\s*ctx\s*,\s*test_sql\s*,\s*"([\w-]+)"', text)
direct = re.findall(r'addTest\(\s*ctx\s*,\s*test_all\s*,\s*"([\w-]+)"', text)
if 'test_sql' not in aggregate or not sql:
    raise SystemExit('build.sig no longer has the shape this plan reads')

times = {}
for line in open(times_tsv, encoding='utf-8'):
    name, seconds = line.split('\t')
    times[name] = float(seconds)
median = statistics.median(times[name] for name in sql if name in times)
bins = [[0.0, []] for _ in range(SQL_SHARDS)]
for name in sorted(sql, key=lambda item: (-times.get(item, median), item)):
    lightest = min(bins, key=lambda entry: entry[0])
    lightest[0] += times.get(name, median)
    lightest[1].append(name)

rest = [steps[var] for var in aggregate if var != 'test_sql'] + direct
if shard == 'all':
    names = ['run-' + name for name in sql] + rest
elif shard == 'rest':
    names = rest
elif re.fullmatch(r'sql-[1-9]', shard) and int(shard[4:]) <= SQL_SHARDS:
    seconds, members = bins[int(shard[4:]) - 1]
    names = ['run-' + name for name in sorted(members)]
    print(f'{shard}: {len(members)} contracts, {seconds / 60:.0f} compile-minutes measured', file=sys.stderr)
else:
    raise SystemExit(f'unknown shard {shard}')
# The build runner takes at most 32 step names in one invocation: one line
# per invocation, the names dealt evenly over as few lines as that allows.
STEP_NAMES = 32
lines = -(-len(names) // STEP_NAMES)
size = -(-len(names) // lines)
for index in range(0, len(names), size):
    print(' '.join(names[index:index + size]))
