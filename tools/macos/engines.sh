#!/bin/bash
# The engines' own tests on a real Mac, on the processor. engines.sh OUT
source "$(dirname "$0")/steps.sh"
parts tools/macos/engines.txt 600 -OReleaseSafe
echo "$bad failed"; exit $((bad > 0))
