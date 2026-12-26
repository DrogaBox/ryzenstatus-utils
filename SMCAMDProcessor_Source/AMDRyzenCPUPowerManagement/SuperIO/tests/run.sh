#!/bin/zsh
# User-space tests of the Super I/O drivers, no hardware access: the NCT67XX
# register tables, and the drivers themselves against a model of the chip or of
# the board controller.
set -euo pipefail
cd "$(dirname "$0")"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
FLAGS=(-std=c++17 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined)
clang++ $FLAGS nct_model_test.cpp -o "$OUT/nct_model_test"
"$OUT/nct_model_test"
for t in fan_handover_test board_temperature_test asus_ec_test dimm_sensors_test; do
    clang++ $FLAGS -Wno-unused-parameter -Wno-unused-function -Istub $t.cpp -o "$OUT/$t"
    "$OUT/$t"
done
