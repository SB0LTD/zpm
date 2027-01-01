#!/bin/bash
# What only a real Mac can say about the app layer. check.sh OUT
# Every step runs, whatever the one before said; the end says how many failed.
source "$(dirname "$0")/steps.sh"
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
parts tools/macos/modules.txt 300
step film-before env FILM_AS_BEFORE=1 sig test -lc --dep objc -Mroot=src/platform/mp4_win32.sig -Mobjc=src/platform/macos/objc.sig # (for a comparison only)
grep -h "python:\|it said:\|pictures at" "$out"/*.txt
echo "$bad failed"; exit $((bad > 0))
