#!/bin/bash
# For Macs with an Intel processor there is no Sig: a computer with Linux builds
# the tests and the engines, and such a Mac runs them.
# intel.sh build OUT (on Linux), intel.sh run OUT (on the Mac)
cd "$(dirname "$0")/../.." || exit 1
out=$2; mkdir -p "$out"; bad=0
Z="-lc -target x86_64-macos.13.0 -mcpu=x86_64_v3"; M=-Mobjc=src/platform/macos/objc.sig
if [ "$1" = build ]; then
  LIB=$(cd "$(dirname "$(command -v sig)")/../lib" && pwd)
  make() { local n=$1; shift; "$@" -femit-bin="$out/$n" > "$out/$n.log" 2>&1 && { rm "$out/$n.log"; echo "$n"; } || { echo "$n: FAILED"; grep -A6 error: "$out/$n.log" | head -40; return 1; }; }
  make probe sig build-exe $Z -Mroot=src/studio/tools/sandbox_probe.sig || bad=1
  make fake_mcp sig build-exe $Z -Mroot=src/studio/tools/mcp_fake.sig || bad=1
  make test-objc sig test --test-no-exec $Z src/platform/macos/objc.sig || bad=1
  while read -r n args; do case "$n" in "#"*|"") continue;; esac; make "test-$n" sig test --test-no-exec $Z $args || bad=1; done < tools/macos/modules.txt
  while read -r n args; do case "$n" in "#"*|"") continue;; esac; make "test-$n" sig test --test-no-exec $Z -OReleaseSafe $args || bad=1; done < tools/macos/engines.txt
  while read -r n args; do case "$n" in decoder_engine|speech_engine|sound_engine|image_engine) make "$n" sig build-exe $Z -OReleaseFast ${args//\$LIB/$LIB} || bad=1;; esac; done < <(cat tools/macos/media.txt tools/macos/models.txt)
  rm -f "$out"/*.o; exit $bad
fi
source tools/macos/steps.sh "$out/said"; B=$(cd "$2" && pwd); chmod +x "$B"/*
sysctl -n machdep.cpu.brand_string; sw_vers -productVersion; system_profiler SPDisplaysDataType | grep -i "chipset\|metal"
export STUDIO_PROBE="$B/probe" STUDIO_FAKE_MCP="$B/fake_mcp"
for t in "$B"/test-*; do step "$(basename "$t")" limit 1000 "$t"; done
get() { mkdir -p "$B/models/$1"; curl -sfL --retry 3 -o "$B/models/$1/$2" "https://huggingface.co/$1/resolve/main/$2"; }
get unsloth/Qwen3-0.6B-GGUF Qwen3-0.6B-Q8_0.gguf; get unsloth/Llama-3.2-1B-Instruct-GGUF Llama-3.2-1B-Instruct-Q4_K_M.gguf
for m in "$B"/models/*/*/*.gguf; do echo "== chat"; python3 -I tools/macos/models.py "$B/decoder_engine" "$m" || bad=1; done
python3 -m venv "$B/py" && "$B/py/bin/pip" -q install numpy 2>&1 | tail -1
# (taking voices apart needs a graphics chip, as on a PC)
"$B/py/bin/python" tools/macos/media.py "$B" "$B/models" "$B/media" fetch looks || bad=1
grep -h "python:" "$B"/said/*.txt
echo "$bad failed"; exit $((bad > 0))
