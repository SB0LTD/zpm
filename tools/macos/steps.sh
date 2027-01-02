# For check.sh and engines.sh: runs steps one by one or side by side and counts
# what failed. The first argument is the folder for what they say.
cd "$(dirname "$0")/../.." || exit 1
out=$1; mkdir -p "$out"; bad=0
step() { local name=$1; shift; echo "== $name"; if "$@" > "$out/$name.txt" 2>&1; then tail -4 "$out/$name.txt"; else echo "FAILED"; grep -n "FAIL\|panic\|error:" -A14 "$out/$name.txt" | head -80; tail -12 "$out/$name.txt"; bad=$((bad + 1)); fi; }
# limit SECONDS COMMAND...: what takes longer is ended, after a look at what it does.
limit() {
  local most=$1; shift; "$@" & local p=$! n=0
  while kill -0 $p 2>/dev/null; do
    sleep 1; n=$((n + 1))
    if [ $n -ge "$most" ]; then
      echo "still running after $most s"
      for q in $(pgrep -P $p) $p; do ps -o pid=,etime=,command= -p "$q" | cut -c1-200; sample "$q" 1 2>/dev/null | sed -n '/Call graph/,/Total number/p' | head -60; done
      pkill -9 -P $p; kill -9 $p; wait $p 2>/dev/null; return 1
    fi
  done
  wait $p
}
# parts LIST SECONDS FLAGS...: the tests of each line of LIST side by side,
# each in its own process, its output whole.
parts() {
  local list=$1 most=$2 name args p; shift 2
  while read -r name args; do
    case "$name" in "#"*|"") continue;; esac
    ( bad=0; step "$name" limit "$most" sig test -lc "$@" $args; exit $bad ) > "$out/$name.step" 2>&1 &
    echo "$!" > "$out/$name.pid"
  done < "$list"
  for p in "$out"/*.pid; do
    wait "$(cat "$p")" || bad=$((bad + 1)); cat "${p%.pid}.step"; rm "$p" "${p%.pid}.step"
  done
}
