#!/bin/bash
# Real models of sound, pictures and training on a real Mac: media.sh OUT media|training|film
cd "$(dirname "$0")/../.." || exit 1
out=$1; mkdir -p "$out/bin" "$out/models"; bad=0
LIB=$(cd "$(dirname "$(command -v sig)")/../lib" && pwd)
python3 -m venv "$out/py" && "$out/py/bin/pip" -q install numpy 2>&1 | tail -1
want=" speech_engine sound_engine image_engine "; [ "$2" = film ] && want=" video_engine "; [ "$2" = training ] && want=" sbai-train export_model decoder_engine "
while read -r name args; do
  case "$want" in *" $name "*) sig build-exe -lc -OReleaseFast -femit-bin="$out/bin/$name" ${args//\$LIB/$LIB} || exit 1;; esac
done < <(cat tools/macos/media.txt tools/macos/models.txt)
if [ "$2" = training ]; then
  m="$out/models/smollm2"; mkdir -p "$m"
  for f in config.json generation_config.json model.safetensors tokenizer.json tokenizer_config.json; do curl -sfL --retry 3 -o "$m/$f" "https://huggingface.co/HuggingFaceTB/SmolLM2-135M-Instruct/resolve/main/$f" || exit 1; done
  echo "== training on the chip"; "$out/py/bin/python" tools/train_engine_test.py "$out/bin/sbai-train" "$m" "$out/work" --card loss again stop full kinds file || bad=1
  TRAIN_TIMES=1 "$out/py/bin/python" tools/train_engine_test.py "$out/bin/sbai-train" "$m" "$out/work" --card draft || bad=1
else
  echo "== media"; "$out/py/bin/python" tools/macos/media.py "$out/bin" "$out/models" "$out/media" fetch $([ "$2" = film ] && echo film || echo speech parts looks paint) || bad=1
fi
exit $bad
