#!/bin/bash
# What only a real Mac can say about the app layer. check.sh OUT
# Every step runs, whatever the one before said; the end says how many failed.
cd "$(dirname "$0")/../.." || exit 1
out=$1; mkdir -p "$out"; bad=0
step() { local name=$1; shift; echo "== $name"; if "$@" > "$out/$name.txt" 2>&1; then tail -4 "$out/$name.txt"; else echo "FAILED"; tail -40 "$out/$name.txt"; bad=$((bad + 1)); fi; }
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
step demo-run "$out/demo" "$out/page"
# The parts side by side: each in its own process, its output whole.
while read -r name args; do
  case "$name" in "#"*|"") continue;; esac
  ( timeout=600; step "$name" perl -e 'alarm shift; exec @ARGV' $timeout sig test -lc $args; exit $bad ) > "$out/$name.step" 2>&1 &
  echo "$!" > "$out/$name.pid"
done < tools/macos/modules.txt
for p in "$out"/*.pid; do
  wait "$(cat "$p")" || bad=$((bad + 1)); cat "${p%.pid}.step"; rm "$p" "${p%.pid}.step"
done
echo "$bad failed"; exit $((bad > 0))
