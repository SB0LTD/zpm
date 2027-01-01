#!/bin/bash
# The graphics chip of a real Mac and the engines' kernels on it. metal.sh OUT
cd "$(dirname "$0")/../.." || exit 1
out=$1; mkdir -p "$out"
sysctl -n machdep.cpu.brand_string hw.memsize hw.optional.arm.FEAT_I8MM hw.optional.arm.FEAT_BF16
sig build-exe -lc -OReleaseFast -femit-bin="$out/probe" --dep objc -Mroot=tools/macos/metal_probe.sig -Mobjc=src/platform/macos/objc.sig && "$out/probe"
