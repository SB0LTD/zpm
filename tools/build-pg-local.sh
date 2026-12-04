#!/usr/bin/env bash
set -euo pipefail

sig=$(realpath "$1")
out=$(realpath -m "$2")
root=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$out/build"
cd "$out/build"

mc=${LLVM_MC:-llvm-mc-18}
objcopy=${LLVM_OBJCOPY:-llvm-objcopy-18}
for program in pg_local_sock_ops pg_local_message; do
    "$sig" build-obj -target bpfel-freestanding -mcpu=v3 -O ReleaseFast -fllvm \
        -fno-emit-bin "-femit-asm=$program.S" "$root/src/$program.sig"
    # The Sig LLVM backend emits exported aliases even for a freestanding
    # image. The assembler only needs the code. LLVM 18 also spells a
    # zero-extending 32-bit register copy differently from the printer.
    sed -i -E '/^(register|verdict|execute|copyTextStage|transmit) = /d; s/^([[:space:]]*)r([0-9]+) = w/\1w\2 = w/' "$program.S"
    "$mc" -triple=bpfel -mcpu=v3 -filetype=obj "$program.S" -o "$program.o"
    "$objcopy" --only-section=.text -O binary "$program.o" "$program.bin"
done
"$objcopy" --only-section=.text.execute -O binary pg_local_message.o pg_local_execution.bin
"$objcopy" --only-section=.text.copy -O binary pg_local_message.o pg_local_text.bin
"$objcopy" --only-section=.text.transmit -O binary pg_local_message.o pg_local_transmission.bin
cp "$root/src/pg_local_launcher.sig" .
ln -sfn "$root/src/platform" platform
ln -sfn "$root/src/db" db
"$sig" build-exe pg_local_launcher.sig -target x86_64-linux-musl -mcpu=baseline \
    -O ReleaseSafe "-femit-bin=$out/pg-local-launcher"
