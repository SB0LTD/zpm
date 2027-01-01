#!/bin/bash
# Real chat models on a real Mac: models.sh OUT. Downloads small ones and wants
# the same answer from the chip as from the processor; says how fast both are.
cd "$(dirname "$0")/../.." || exit 1
out=$1; mkdir -p "$out/models"; bad=0
LIB=$(cd "$(dirname "$(command -v sig)")/../lib" && pwd)
while read -r name args; do
  case "$name" in "#"*|"") continue;; esac
  sig build-exe -lc -OReleaseFast -femit-bin="$out/$name" ${args//\$LIB/$LIB} || exit 1
done < tools/macos/models.txt
get() { mkdir -p "$out/models/$1"; curl -sfL --retry 3 -o "$out/models/$1/$2" "https://huggingface.co/$1/resolve/main/$2" || echo "could not get $2"; }
get unsloth/Qwen3.5-0.8B-GGUF Qwen3.5-0.8B-Q4_K_M.gguf &
get unsloth/Qwen3.5-0.8B-GGUF mmproj-F16.gguf &
get unsloth/Qwen3-0.6B-GGUF Qwen3-0.6B-Q8_0.gguf &
get unsloth/Llama-3.2-1B-Instruct-GGUF Llama-3.2-1B-Instruct-Q4_K_M.gguf &
get unsloth/gemma-3-1b-it-GGUF gemma-3-1b-it-Q4_K_M.gguf &
wait
for m in "$out"/models/*/*/[!m]*.gguf; do python3 -I tools/macos/models.py "$out/decoder_engine" "$m" || bad=1; done
exit $bad
