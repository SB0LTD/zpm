#!/usr/bin/env bash
# Builds tools/decoder_engine.sig for Linux with an NVIDIA card, also from
# Windows (Git Bash). build.sig does not hold this program: sbai's does, for
# the system it runs on, and the modules below are those of its table.
#
#   tools/decoder_linux.sh [OUT]            zig-out/linux/decoder_engine
#   tools/decoder_linux.sh --check          only compiles
#   tools/decoder_linux.sh --test MODULE    the module's unit tests, on Linux
#
# SIG      the compiler (sig)
# SIG_LIB  its lib folder, when it is not found
# TARGET   x86_64-linux-gnu.2.31: runs on systems with that glibc or a newer one
# CPU      x86_64_v3: AVX2 and FMA, which the engine asks for anyway
# MODE     ReleaseFast; ReleaseSafe for tests
#
# The program needs glibc and NVIDIA's driver (libcuda.so.1), which it opens
# when it starts, and no CUDA toolkit.
set -euo pipefail
cd "$(dirname "$0")/.."
sig=${SIG:-sig}

modules='
inflate src/core/inflate.sig
png_decode src/image/png_decode.sig inflate
webp_decode src/image/webp_decode.sig vp8_tables
picture src/image/picture.sig png_decode jpeg_decode webp_decode bmp_decode
tts_kokoro src/tts/kokoro/root.sig safetensors
json_pull src/core/json_pull.sig
worker_thread src/platform/worker_thread.sig
engine_protocol src/core/engine_protocol.sig json_pull
png_encode src/image/png_encode.sig
jpeg_decode src/image/jpeg_decode.sig
vp8_tables src/va/vp8_tables.sig
bmp_decode src/image/bmp_decode.sig
unicode src/core/unicode/unicode.sig
js src/js/root.sig unicode
wav_read src/core/wav_read.sig
db_file src/platform/db_file.sig
sha256 src/core/sha256.sig
sig_math src/core/sig_math.sig
sig_mem src/core/sig_mem.sig
gguf src/core/gguf.sig sig_math sig_mem
tokenizer_index src/core/tokenizer_index.sig gguf sig_math sig_mem
tokenizer src/core/tokenizer.sig gguf sig_math sig_mem tokenizer_index
sampling src/core/sampling.sig sig_math
engine_stdio src/platform/engine_stdio.sig
chat_encode src/core/chat_encode.sig json_pull engine_protocol gguf tokenizer unicode
engine_serve src/core/engine_serve.sig engine_protocol chat_encode sampling
page_region src/platform/page_region.sig
model_export src/core/export/root.sig db_file json_pull sha256 worker_thread
sig_text src/core/sig_text.sig
safetensors src/core/safetensors.sig sig_text
dense src/llm/embedding/dense.sig tts_kokoro
protobuf src/core/protobuf.sig
task_pool src/llm/embedding/task_pool.sig worker_thread
unigram src/llm/embedding/unigram.sig protobuf
resize_bicubic src/image/resize_bicubic.sig
quantized_linear src/core/quantized_linear.sig
image_gen src/image_gen/root.sig gguf safetensors tokenizer tokenizer_index unicode tts_kokoro task_pool json_pull protobuf quantized_linear
video_gen src/video_gen/root.sig image_gen safetensors task_pool unigram unicode model_export
train src/train/root.sig tts_kokoro safetensors task_pool model_export page_region json_pull db_file gguf tokenizer tokenizer_index unicode sha256 js worker_thread image_gen video_gen picture resize_bicubic png_encode
speech_to_text src/audio/speech_to_text.sig dense task_pool wav_read
decoder src/decoder/root.sig train model_export page_region gguf tokenizer unicode task_pool quantized_linear engine_protocol dense speech_to_text
'

lib=${SIG_LIB:-}
if [ -z "$lib" ]; then
  real=$(readlink -f "$(command -v "$sig")")
  for at in "$(dirname "$real")/../lib" "$(dirname "$real")/lib" "$(dirname "$real")/../lib/sig"; do
    if [ -f "$at/sig/process.sig" ]; then lib=$at; break; fi
  done
fi
[ -f "$lib/sig/process.sig" ] || { echo "decoder_linux: set SIG_LIB to the compiler's lib folder" >&2; exit 2; }
lib=$(cd "$lib" && pwd)
# Git Bash: the compiler wants C:/...
if command -v cygpath >/dev/null; then lib=$(cygpath -m "$lib"); fi

declare -A path needs
path[sig_process]=$lib/sig/process.sig
needs[sig_process]=
while read -r name file rest; do
  [ -n "$name" ] || continue
  path[$name]=$file
  needs[$name]=$rest
done <<<"$modules"

what=build-exe
root=tools/decoder_engine.sig
top="sig_process engine_protocol engine_serve engine_stdio tts_kokoro decoder"
mode=${MODE:-ReleaseFast}
case ${1:-} in
  --check) emit=-fno-emit-bin ;;
  --test)
    module=${2:?which module}
    root=${path[$module]:?no such module}
    top=${needs[$module]}
    what=test
    mode=${MODE:-ReleaseSafe}
    emit= ;;
  *)
    out=${1:-zig-out/linux/decoder_engine}
    mkdir -p "$(dirname "$out")"
    emit=-femit-bin=$out ;;
esac

# What the root needs, and what that needs.
used=" "
todo=$top
while [ -n "$todo" ]; do
  more=
  for name in $todo; do
    case $used in *" $name "*) continue ;; esac
    used+="$name "
    more+=" ${needs[$name]}"
  done
  todo=${more# }
  [ -n "${todo// /}" ] || todo=
done

# The kernels for the processor are for the LLVM backend.
args=("$what" -O "$mode" -target "${TARGET:-x86_64-linux-gnu.2.31}" -mcpu "${CPU:-x86_64_v3}" -fllvm)
if [ -n "$emit" ]; then args+=("$emit"); fi
for name in $top; do args+=(--dep "$name"); done
args+=("-Mroot=$root")
for name in $used; do
  for need in ${needs[$name]}; do args+=(--dep "$need"); done
  args+=("-M$name=${path[$name]}")
done
args+=(-lc)
exec "$sig" "${args[@]}"
