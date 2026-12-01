"""Run the complete database contract graph in bounded CI jobs.

Only literal members of test-sql are partitioned. The remaining original
aggregates stay intact, including dynamic/OS-specific test-db members. Refuse
unrecognized SQL membership instead of silently omitting a future contract.
Every job writes its actual invocation results; the collector requires all
fifteen platform/shard receipts and a successful complete job matrix.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import statistics
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
PLATFORMS = ("ubuntu-latest", "macos-latest", "windows-latest")
SHARDS = ("sql-1", "sql-2", "sql-3", "sql-4", "platform")
PLATFORM_STEPS = ("test-db", "test-workers", "test-resource-budget",
                  "test-packed-integer", "test-machine-resources", "test-parallel-read")
BATCH_SIZE = 32  # Supported by the pinned pre-0.6.7 build runner too.


def sha(data):
    return hashlib.sha256(data).hexdigest()


def write_json(path, value):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(path.suffix + ".tmp")
    temporary.write_text(json.dumps(value, indent=2) + "\n", encoding="utf-8")
    temporary.replace(path)


def plan(build_source, timings):
    text = re.sub(r'"(?:\\.|[^"\\])*"|//[^\n]*',
                  lambda match: match[0] if match[0].startswith('"') else "", build_source)
    members = re.findall(r'addContract\(\s*ctx\s*,\s*test_sql\s*,\s*"([\w-]+)"', text)
    calls = re.findall(r"addContract\(\s*ctx\s*,\s*test_sql\s*,", text)
    if not members or len(members) != len(calls) or len(set(members)) != len(members):
        raise ValueError("SQL contract membership is empty, dynamic or duplicated")
    remainder = re.sub(r'const\s+test_sql\s*=\s*try\s+ctx\.addStep\([^;]+;', "", text)
    remainder = re.sub(r'try\s+ctx\.addDependency\(\s*test_all\s*,\s*test_sql\s*\);', "", remainder)
    remainder = re.sub(r'addContract\(\s*ctx\s*,\s*test_sql\s*,\s*"[\w-]+"', "", remainder)
    remainder = re.sub(r'"(?:\\.|[^"\\])*"', '""', remainder)
    if re.search(r"\btest_sql\b", remainder):
        raise ValueError("unrecognized test-sql membership; update the planner")
    named = set(re.findall(r'ctx\.addStep\(\s*"([\w-]+)"', text))
    if not set(PLATFORM_STEPS).issubset(named):
        raise ValueError("a required platform aggregate is missing")
    weights = {}
    for line in timings.splitlines():
        if not line.strip():
            continue
        name, value = line.split("\t")
        value = float(value)
        if not 0 < value < float("inf") or name in weights:
            raise ValueError("invalid or duplicate compile-time observation")
        weights[name] = value
    observed = [weights[name] for name in members if name in weights]
    fallback = statistics.median(observed) if observed else 1.0
    # The team's measured LPT scheduling guides balance only, never membership.
    bins = [[0.0, []] for _ in range(4)]
    for name in sorted(members, key=lambda item: (-weights.get(item, fallback), item)):
        lightest = min(bins, key=lambda item: item[0])
        lightest[0] += weights.get(name, fallback)
        lightest[1].append("run-" + name)
    shards = {name: sorted(bins[i][1]) for i, name in enumerate(SHARDS[:4])}
    shards["platform"] = list(PLATFORM_STEPS)
    actual = [name for shard in SHARDS[:4] for name in shards[shard]]
    if len(actual) != len(members) or set(actual) != {"run-" + name for name in members}:
        raise ValueError("SQL shard coverage differs from the build graph")
    return dict(schema=1, build_sha256=sha(build_source.encode()),
                timings_sha256=sha(timings.encode()), shards=shards)


def current_plan():
    return plan((ROOT / "build.sig").read_text(encoding="utf-8"),
                (ROOT / "tools/testdata/database_compile_seconds.tsv").read_text(encoding="utf-8"))


def batches(names):
    return [names[index:index + BATCH_SIZE] for index in range(0, len(names), BATCH_SIZE)]


def invocation(compiler, lib, platform, names):
    argv = [compiler, "build", *names, "-Doptimize=ReleaseSafe", "-Dstrip=true",
            "-j2", "--keep-going", "--Sig-lib-dir", lib]
    if platform == "macos-latest":
        argv.append("-Dlink-libc=true")
    return argv


def run_shard(args):
    expected = current_plan()
    selected = expected["shards"][args.shard]
    receipt = dict(schema=1, source=subprocess.check_output(
        ["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip(),
        workflow_run=os.environ.get("GITHUB_RUN_ID"),
        run_attempt=os.environ.get("GITHUB_RUN_ATTEMPT"), platform=args.platform,
        shard=args.shard, plan=expected, selected=selected,
        sig_release=os.environ.get("SIG_RELEASE_TAG"),
        sig_archive_sha256=os.environ.get("SIG_RELEASE_SHA256"),
        compiler=args.compiler, lib=args.lib, passed=False, commands=[])
    write_json(args.report, receipt)
    try:
        for names in batches(selected):
            argv = invocation(args.compiler, args.lib, args.platform, names)
            entry = dict(steps=names, argv=argv, returncode=None)
            receipt["commands"].append(entry)
            write_json(args.report, receipt)
            print(json.dumps(dict(platform=args.platform, shard=args.shard, steps=names)), flush=True)
            started = time.monotonic()
            result = subprocess.run(argv, cwd=ROOT)
            entry.update(returncode=result.returncode, seconds=time.monotonic() - started)
            write_json(args.report, receipt)
            if result.returncode:
                raise RuntimeError("database contract invocation failed")
        receipt["passed"] = True
    finally:
        write_json(args.report, receipt)


def verify(receipts, expected, source, workflow_run, matrix_result):
    if not re.fullmatch(r"[0-9a-f]{40}", source or "") or not workflow_run:
        raise ValueError("missing immutable CI source/run identity")
    if matrix_result != "success":
        raise ValueError("the full contract/native/CLI matrix did not pass")
    required = {(platform, shard) for platform in PLATFORMS for shard in SHARDS}
    seen = set()
    toolchains = {}
    for receipt in receipts:
        key = receipt["platform"], receipt["shard"]
        if key not in required or key in seen:
            raise ValueError("unexpected or duplicate database shard")
        seen.add(key)
        selected = expected["shards"][key[1]]
        if (receipt.get("passed") is not True or receipt.get("source") != source or
                receipt.get("workflow_run") != workflow_run or receipt.get("plan") != expected or
                receipt.get("selected") != selected):
            raise ValueError("failed or mismatched database shard provenance")
        commands = receipt.get("commands", [])
        if ([command.get("steps") for command in commands] != batches(selected) or
                any(command.get("returncode") != 0 for command in commands)):
            raise ValueError("missing, failed or altered contract invocation")
        if not receipt.get("compiler") or not receipt.get("lib"):
            raise ValueError("missing compiler/library identity")
        if any(command.get("argv") != invocation(receipt["compiler"], receipt["lib"], key[0], command["steps"])
               for command in commands):
            raise ValueError("contract invocation flags or selected steps differ")
        toolchain = receipt.get("sig_release"), receipt.get("sig_archive_sha256")
        if not toolchain[0] or not re.fullmatch(r"[0-9a-f]{64}", toolchain[1] or ""):
            raise ValueError("missing verified toolchain identity")
        if key[0] in toolchains and toolchains[key[0]] != toolchain:
            raise ValueError("toolchain differs between shards on one platform")
        toolchains[key[0]] = toolchain
    if seen != required:
        raise ValueError("database platform/shard coverage is incomplete")
    return dict(schema=1, passed=True, source=source, workflow_run=workflow_run,
                platforms=list(PLATFORMS), shards=list(SHARDS), receipts=len(receipts),
                sql_contracts_per_platform=sum(len(expected["shards"][s]) for s in SHARDS[:4]),
                platform_aggregates=list(PLATFORM_STEPS), plan=expected)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    show = commands.add_parser("plan")
    show.add_argument("--report", type=Path, required=True)
    run = commands.add_parser("run")
    run.add_argument("--compiler", required=True)
    run.add_argument("--lib", required=True)
    run.add_argument("--platform", choices=PLATFORMS, required=True)
    run.add_argument("--shard", choices=SHARDS, required=True)
    run.add_argument("--report", type=Path, required=True)
    collect = commands.add_parser("verify")
    collect.add_argument("--reports", type=Path, required=True)
    collect.add_argument("--matrix-result", required=True)
    collect.add_argument("--report", type=Path, required=True)
    args = parser.parse_args()
    if args.command == "plan":
        result = current_plan()
        write_json(args.report, result)
        print(json.dumps({key: len(value) for key, value in result["shards"].items()}))
    elif args.command == "run":
        run_shard(args)
    else:
        try:
            records = [json.loads(path.read_text(encoding="utf-8")) for path in args.reports.rglob("database-shard-*.json")]
            result = verify(records, current_plan(), subprocess.check_output(
                ["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip(),
                os.environ.get("GITHUB_RUN_ID"), args.matrix_result)
        except (ValueError, KeyError, TypeError, OSError) as error:
            write_json(args.report, dict(schema=1, passed=False, error=str(error)))
            raise
        write_json(args.report, result)
        print(json.dumps({key: value for key, value in result.items() if key != "plan"}))


if __name__ == "__main__":
    main()
