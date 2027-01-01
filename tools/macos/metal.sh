#!/bin/bash
# The graphics chip of a real Mac and the engines' kernels on it. metal.sh OUT
cd "$(dirname "$0")/../.." || exit 1
out=$1; mkdir -p "$out"; bad=0
M="--dep objc --dep ptx_msl -Mmetal_card=src/platform/macos/metal_card.sig -Mobjc=src/platform/macos/objc.sig -Mptx_msl=src/gpu/ptx_msl.sig"
echo "== layer"
sig test -lc --dep objc --dep ptx_msl -Mroot=src/platform/macos/metal_card.sig -Mobjc=src/platform/macos/objc.sig -Mptx_msl=src/gpu/ptx_msl.sig 2>&1 | head -150 || bad=1
[ "${PIPESTATUS[0]}" = 0 ] || bad=1
echo "== products"; swiftc -O -o "$out/peak" tools/macos/peak.swift && "$out/peak" tools/macos/peak.metal
sig build-exe -lc -OReleaseFast -femit-bin="$out/products" --dep metal_card --dep decoder_kernels --dep image_kernels -Mroot=tools/macos/metal_products.sig $M -Mdecoder_kernels=src/decoder/card_kernels.sig -Mimage_kernels=src/image_gen/kernels.sig && "$out/products" src/decoder/card_kernels.ptx src/image_gen/kernels.ptx || bad=1
echo "== kernels"
sig build-exe -lc -OReleaseSafe -femit-bin="$out/kernels" --dep metal_card --dep ptx_msl -Mroot=tools/macos/metal_kernels.sig $M || exit 1
for f in decoder/card_kernels decoder/card_look image_gen/kernels sound/kernels sound/voices/kernels train/card_kernels; do
  "$out/kernels" 256 src/$f.ptx > "$out/${f//\//-}.txt" 2>&1 || { bad=1; echo "$f: not all"; }
done
cat "$out"/*-*.txt | cut -c1-600
# Kernels with real work, each against what the processor makes of it.
LIB=$(cd "$(dirname "$(command -v sig)")/../lib" && pwd)
while read -r name args; do
  case "$name" in "#"*|"") continue;; esac
  echo "== $name"
  sig build-exe -lc -OReleaseFast -femit-bin="$out/$name" ${args//\$LIB/$LIB} || { bad=1; continue; }
done < tools/macos/programs.txt
for what in operators models; do
  echo "== training: $what"; "$out/train_card_check" $what > "$out/$what.txt" 2>&1 || { bad=1; grep -i "fail\|differ\|far\|error\|wrong" "$out/$what.txt" | head -60; }
  tail -25 "$out/$what.txt"
done
exit $bad
