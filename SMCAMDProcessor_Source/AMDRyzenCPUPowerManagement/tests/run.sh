#!/bin/zsh
# User-space tests of the CPU kext: the GPU that feeds the fan curve, and the
# core a waking thread goes to.
set -euo pipefail
cd "$(dirname "$0")"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
xcrun clang++ -std=c++17 -O1 -g -Wall -Wextra -Werror gpu_fan_source_test.cpp -o "$OUT/gpu_fan_source_test"
"$OUT/gpu_fan_source_test"
xcrun clang -std=gnu11 -O1 -g -Wall -Wextra -Werror -Wno-unused-parameter -fsanitize=address,undefined \
    -Istub wake_core_test.c -o "$OUT/wake_core_test"
"$OUT/wake_core_test"
