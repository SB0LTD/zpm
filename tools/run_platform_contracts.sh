#!/usr/bin/env bash
# Run the hosted contracts of the platform modules that carry SB0 prongs
# (their hosted paths must be unchanged), directly with `sig run`.
# Usage: tools/run_platform_contracts.sh [-O mode]
set -uo pipefail
cd "$(dirname "$0")/.."
SIG="${SIG:-sig}"
MODE="${MODE:-ReleaseSafe}"
P=src/platform
failed=0
run() {
  local name=$1; shift
  if "$SIG" run "-O$MODE" "$@" >".sig-cache/contract-$name.log" 2>&1; then
    echo "PASS $name: $(tail -n 1 ".sig-cache/contract-$name.log")"
  else
    echo "FAIL $name"; tail -n 20 ".sig-cache/contract-$name.log"; failed=1
  fi
}
mkdir -p .sig-cache sig-out
run db_file --dep db_file --dep durable_log -Mroot=tests/test_db_file.sig -Mdb_file=$P/db_file.sig -Mdurable_log=src/db/durable_log.sig
run entropy --dep entropy -Mroot=tests/test_entropy.sig -Mentropy=$P/entropy.sig
run wall_clock --dep wall_clock -Mroot=tests/test_wall_clock.sig -Mwall_clock=$P/wall_clock.sig
run page_region --dep page_region -Mroot=tests/test_page_region.sig -Mpage_region=$P/page_region.sig
run tcp_server --dep tcp_server -Mroot=tests/test_tcp_server.sig -Mtcp_server=$P/tcp_server.sig
run worker_thread --dep worker_thread -Mroot=tests/test_worker_thread.sig -Mworker_thread=$P/worker_thread.sig
run rwlock --dep worker_thread -Mroot=tests/test_rwlock.sig -Mworker_thread=$P/worker_thread.sig
run lane_pool --dep lane_pool --dep worker_thread -Mroot=tests/test_lane_pool.sig --dep worker_thread -Mlane_pool=$P/lane_pool.sig -Mworker_thread=$P/worker_thread.sig
run budgeted_region --dep budgeted_region --dep page_region --dep resource_budget -Mroot=tests/test_budgeted_region.sig \
  --dep page_region --dep resource_budget -Mbudgeted_region=$P/budgeted_region.sig -Mpage_region=$P/page_region.sig -Mresource_budget=src/core/resource_budget.sig
run host_helpers --dep worker_thread --dep db_file --dep tcp_server --dep wall_clock -Mroot=tests/test_platform_host_helpers.sig   -Mworker_thread=$P/worker_thread.sig -Mdb_file=$P/db_file.sig -Mtcp_server=$P/tcp_server.sig -Mwall_clock=$P/wall_clock.sig
run sb0_block_fs --dep sb0_block_fs -Mroot=tests/test_sb0_block_fs.sig -Msb0_block_fs=$P/sb0/block_fs.sig
run sb0_page_arena --dep sb0_page_arena -Mroot=tests/test_sb0_page_arena.sig -Msb0_page_arena=$P/sb0/page_arena.sig
exit $failed
