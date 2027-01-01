#!/bin/bash
# The graphics chip of a real Mac and the engines' kernels on it. metal.sh OUT
cd "$(dirname "$0")/../.." || exit 1
out=$1; mkdir -p "$out"; bad=0
M="--dep objc --dep ptx_msl -Mmetal_card=src/platform/macos/metal_card.sig -Mobjc=src/platform/macos/objc.sig -Mptx_msl=src/gpu/ptx_msl.sig"
echo "== layer"
sig test -lc --dep objc --dep ptx_msl -Mroot=src/platform/macos/metal_card.sig -Mobjc=src/platform/macos/objc.sig -Mptx_msl=src/gpu/ptx_msl.sig 2>&1 | head -150 || bad=1
[ "${PIPESTATUS[0]}" = 0 ] || bad=1
echo "== kernels"
sig build-exe -lc -OReleaseSafe -femit-bin="$out/kernels" --dep metal_card --dep ptx_msl -Mroot=tools/macos/metal_kernels.sig $M || exit 1
for f in decoder/card_kernels decoder/card_look image_gen/kernels sound/kernels sound/voices/kernels train/card_kernels; do
  "$out/kernels" 256 src/$f.ptx > "$out/${f//\//-}.txt" 2>&1 || { bad=1; echo "$f: not all"; }
done
cat "$out"/*-*.txt | cut -c1-600
exit $bad
