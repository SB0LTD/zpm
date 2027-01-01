#!/bin/bash
# What only a real Mac can say about the app layer. check.sh OUT
# Every step runs, whatever the one before said; the end says how many failed.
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
Z=src
demo() {
  sig build-exe -lc -OReleaseFast -femit-bin="$out/demo" \
    --dep ui_kit --dep app_window --dep win32 --dep gl -Mroot=$Z/ui/kit/demo.sig \
    --dep materials --dep gl --dep inflate --dep opentype --dep png_encode -Mui_kit=$Z/ui/kit/kit.sig \
    --dep ui_kit --dep win32 --dep objc -Mapp_window=$Z/platform/app_window.sig \
    -Mobjc=$Z/platform/macos/objc.sig -Mwin32=$Z/platform/win32.sig -Mgl=$Z/platform/gl.sig \
    --dep gl -Mmaterials=$Z/render/materials.sig -Minflate=$Z/core/inflate.sig \
    -Mopentype=$Z/font/opentype.sig -Mpng_encode=$Z/image/png_encode.sig
}
sw_vers
step objc sig test -lc $Z/platform/macos/objc.sig
step demo-build demo
step demo-run limit 100 "$out/demo" "$out/page"
# What the tests of the tools start: the sandbox's probe and a server of tools.
sig build-exe -lc -femit-bin="$out/probe" -Mroot=$Z/studio/tools/sandbox_probe.sig && export STUDIO_PROBE="$out/probe"
sig build-exe -lc -femit-bin="$out/fake_mcp" -Mroot=$Z/studio/tools/mcp_fake.sig && export STUDIO_FAKE_MCP="$out/fake_mcp"
# The parts side by side: each in its own process, its output whole.
while read -r name args; do
  case "$name" in "#"*|"") continue;; esac
  ( bad=0; step "$name" limit 300 sig test -lc $args; exit $bad ) > "$out/$name.step" 2>&1 &
  echo "$!" > "$out/$name.pid"
done < tools/macos/modules.txt
for p in "$out"/*.pid; do
  wait "$(cat "$p")" || bad=$((bad + 1)); cat "${p%.pid}.step"; rm "$p" "${p%.pid}.step"
done
echo "$bad failed"; exit $((bad > 0))
