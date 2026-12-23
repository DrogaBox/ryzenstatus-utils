#!/bin/zsh
# User-space tests of the Super I/O drivers, no hardware access: the NCT67XX
# register tables, and the drivers themselves against a model of the chip.
set -euo pipefail
cd "$(dirname "$0")"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
FLAGS=(-std=c++17 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined)
clang++ $FLAGS nct_model_test.cpp -o "$OUT/nct_model_test"
"$OUT/nct_model_test"
clang++ $FLAGS -Wno-unused-parameter -Istub fan_handover_test.cpp -o "$OUT/fan_handover_test"
"$OUT/fan_handover_test"
