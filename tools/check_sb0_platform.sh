#!/usr/bin/env bash
# Build-check the native SB0 platform backends for aarch64-sb0 and run their
# host contracts. Usage: tools/check_sb0_platform.sh [output-dir]
# Every SB0 consumer of the platform modules wires the named module
# `sb0_sys` (src/platform/sb0/sys.sig, itself depending on `sb0_abi`) into
# each of them, as below.
set -euo pipefail
cd "$(dirname "$0")/.."
SIG="${SIG:-sig}"
OUT="${1:-.sig-cache/sb0-platform}"
mkdir -p "$OUT"
P=src/platform
"$SIG" build-exe -target aarch64-sb0 -OReleaseSmall -fno-stack-check -fno-stack-protector -fno-unwind-tables \
  --dep db_file --dep tcp_server --dep entropy --dep wall_clock --dep worker_thread --dep page_region \
  --dep lane_pool --dep machine_resources --dep sb0_sys -Mroot=tests/sb0_platform_smoke.sig \
  --dep sb0_sys -Mdb_file=$P/db_file.sig \
  --dep sb0_sys -Mtcp_server=$P/tcp_server.sig \
  --dep sb0_sys -Mentropy=$P/entropy.sig \
  --dep sb0_sys -Mwall_clock=$P/wall_clock.sig \
  --dep sb0_sys -Mworker_thread=$P/worker_thread.sig \
  --dep sb0_sys -Mpage_region=$P/page_region.sig \
  --dep worker_thread -Mlane_pool=$P/lane_pool.sig \
  --dep resource_observation --dep resource_budget --dep sb0_sys -Mmachine_resources=$P/machine_resources.sig \
  -Mresource_observation=src/core/resource_observation.sig \
  -Mresource_budget=src/core/resource_budget.sig \
  --dep sb0_abi -Msb0_sys=$P/sb0/sys.sig \
  -Msb0_abi=$P/sb0/abi_v0.sig \
  -femit-bin="$OUT/sb0_platform_smoke.sb0x"
head -c 4 "$OUT/sb0_platform_smoke.sb0x" | grep -q SB0X
echo "aarch64-sb0 platform smoke image: $OUT/sb0_platform_smoke.sb0x ($(wc -c < "$OUT/sb0_platform_smoke.sb0x") bytes)"
# The SB0 linker turns a missing extern into a call to address 0 silently.
python3 tools/sb0_branch_check.py "$OUT/sb0_platform_smoke.sb0x"
"$SIG" run -OReleaseSafe --dep sb0_block_fs -Mroot=tests/test_sb0_block_fs.sig -Msb0_block_fs=$P/sb0/block_fs.sig
"$SIG" run -OReleaseSafe --dep sb0_page_arena -Mroot=tests/test_sb0_page_arena.sig -Msb0_page_arena=$P/sb0/page_arena.sig
